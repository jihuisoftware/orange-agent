//! One scheduler per open personal profile. Wakeups are hints, never grants.
//! The backend checks the original revision and authorization at dispatch.
use crate::journal::{Claim, PARALLEL};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, VecDeque},
    future::Future,
    sync::{Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::{
    sync::{Notify, watch},
    task::JoinSet,
    time::Instant,
};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Due {
    pub id: String,
    pub revision: String,
    pub start: i64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Command {
    Refresh,
    ObserveMissions { enabled: bool },
    RetryReady,
    PauseAtBoundary { id: String, revision: String },
    Suspend,
    Resume,
}
#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    pub sequence: u64,
    pub suspended: bool,
    pub closed: bool,
    pub missions_enabled: bool,
    pub active: Vec<String>,
    pub running: Option<Due>,
    pub pause_requested: bool,
    pub blocked: BTreeMap<String, (String, String)>,
    pub issue: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Event {
    pub sequence: u64,
    pub kind: String,
    pub id: String,
    pub revision: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Update {
    pub snapshot: Snapshot,
    pub reset: bool,
    pub events: Vec<Event>,
}
#[derive(Default)]
struct State {
    view: Snapshot,
    history: VecDeque<Event>,
}
struct Inner {
    state: Mutex<State>,
    changed: watch::Sender<u64>,
    wake: Notify,
}
#[derive(Clone)]
pub struct Control(Arc<Inner>);
impl Default for Control {
    fn default() -> Self {
        Self(Arc::new(Inner {
            state: Mutex::default(),
            changed: watch::channel(0).0,
            wake: Notify::new(),
        }))
    }
}
const HISTORY: usize = 64;

impl Control {
    fn change(
        &self,
        kind: &str,
        id: &str,
        revision: &str,
        edit: impl FnOnce(&mut Snapshot) -> bool,
    ) -> bool {
        let Ok(mut state) = self.0.state.lock() else {
            return false;
        };
        if state.view.closed || !edit(&mut state.view) {
            return false;
        }
        state.view.sequence += 1;
        let sequence = state.view.sequence;
        if state.history.len() == HISTORY {
            state.history.pop_front();
        }
        state.history.push_back(Event {
            sequence,
            kind: kind.into(),
            id: id.into(),
            revision: revision.into(),
        });
        self.0.changed.send_replace(sequence);
        true
    }
    pub fn snapshot(&self) -> Snapshot {
        self.0
            .state
            .lock()
            .map(|s| s.view.clone())
            .unwrap_or(Snapshot {
                closed: true,
                ..Default::default()
            })
    }
    pub fn command(&self, cmd: Command) -> bool {
        let ok = self.change("control", "", "", |state| {
            match cmd {
                Command::Refresh => {}
                Command::ObserveMissions { enabled } => state.missions_enabled = enabled,
                Command::RetryReady => {
                    state.blocked.clear();
                    state.issue = None;
                }
                Command::PauseAtBoundary { id, revision } => {
                    if !state
                        .running
                        .as_ref()
                        .is_some_and(|v| v.id == id && v.revision == revision)
                    {
                        return false;
                    }
                    state.pause_requested = true;
                }
                Command::Suspend => state.suspended = true,
                Command::Resume => state.suspended = false,
            }
            true
        });
        if ok {
            self.0.wake.notify_one();
        }
        ok
    }
    pub fn close(&self) {
        self.change("closed", "", "", |s| {
            s.closed = true;
            s.suspended = true;
            true
        });
        self.0.wake.notify_one();
    }
    pub fn wake_queue(&self) {
        if self.change("queue_changed", "", "", |_| true) {
            self.0.wake.notify_one();
        }
    }
    pub fn update(&self, after: u64) -> Update {
        let Ok(state) = self.0.state.lock() else {
            return Update {
                snapshot: Snapshot {
                    closed: true,
                    ..Default::default()
                },
                reset: true,
                events: vec![],
            };
        };
        let reset = after == 0
            || after > state.view.sequence
            || state
                .history
                .front()
                .is_some_and(|e| e.sequence > after.saturating_add(1));
        Update {
            snapshot: state.view.clone(),
            reset,
            events: if reset {
                vec![]
            } else {
                state
                    .history
                    .iter()
                    .filter(|e| e.sequence > after)
                    .cloned()
                    .collect()
            },
        }
    }
    /// Subscribe before reading to avoid missing a notification at the cut.
    pub async fn wait(&self, after: u64, timeout: Duration) -> Update {
        let mut rx = self.0.changed.subscribe();
        let current = self.update(after);
        if current.snapshot.closed || current.snapshot.sequence != after || timeout.is_zero() {
            return current;
        }
        let _ = tokio::time::timeout(timeout.min(Duration::from_secs(30)), rx.changed()).await;
        self.update(after)
    }
}

pub type Outcome<T> = Result<T, String>;
/// All methods run outside the scheduler lock. Implementations must make
/// durable claims before I/O and return only safe machine error codes.
pub trait Backend: Send + Sync + 'static {
    fn take(
        &self,
        allow_local: bool,
    ) -> impl Future<Output = Outcome<(Option<Claim>, Option<i64>)>> + Send;
    fn execute(&self, claim: Claim) -> impl Future<Output = Outcome<()>> + Send;
    fn due(&self) -> impl Future<Output = Outcome<Vec<Due>>> + Send;
    fn advance(&self, mission: &Due) -> impl Future<Output = Outcome<(String, bool)>> + Send;
    fn pause(&self, id: &str, revision: &str) -> impl Future<Output = Outcome<String>> + Send;
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |t| t.as_secs() as i64)
}
fn pick(
    mut tasks: Vec<Due>,
    view: &Snapshot,
    last: Option<&str>,
    at: i64,
) -> (Option<Due>, Option<i64>) {
    tasks.retain(|t| {
        !view
            .blocked
            .get(&t.id)
            .is_some_and(|(rev, _)| rev == &t.revision)
    });
    let next = tasks.iter().filter(|t| t.start > at).map(|t| t.start).min();
    let due = tasks
        .into_iter()
        .filter(|t| t.start <= at)
        .min_by_key(|t| (Some(t.id.as_str()) == last, t.start, t.id.clone()));
    (due, next)
}

enum Completed {
    Turn {
        local: bool,
        id: String,
        outcome: Outcome<()>,
    },
    Mission {
        due: Due,
        outcome: Outcome<String>,
    },
}
fn earlier(a: Option<i64>, b: Option<i64>) -> Option<i64> {
    a.into_iter().chain(b).min()
}

pub struct Scheduler<B> {
    backend: Arc<B>,
    control: Control,
}
impl<B: Backend> Scheduler<B> {
    pub fn new(backend: B, control: Control) -> Self {
        Self {
            backend: Arc::new(backend),
            control,
        }
    }

    async fn launch(
        &self,
        workers: &mut JoinSet<Completed>,
        local: &mut bool,
        last: Option<&str>,
        mission_after: Instant,
    ) -> Outcome<Option<Duration>> {
        let mut wait = None;
        let mut expiry = None;
        let c = &self.control;
        let view = c.snapshot();
        if view.closed || view.suspended {
            return Ok(None);
        }
        if view.missions_enabled && !*local && workers.len() < PARALLEL {
            let tasks = self.backend.due().await?;
            let at = now();
            let (due, next) = pick(tasks, &c.snapshot(), last, at);
            expiry = next;
            if let Some(due) = due {
                if Instant::now() < mission_after {
                    wait = Some(mission_after.saturating_duration_since(Instant::now()));
                } else if c.change("mission_started", &due.id, &due.revision, |s| {
                    if s.suspended || !s.missions_enabled || s.running.is_some() {
                        return false;
                    }
                    s.running = Some(due.clone());
                    s.pause_requested = false;
                    true
                }) {
                    *local = true;
                    let b = self.backend.clone();
                    let handle = c.clone();
                    workers.spawn(async move {
                        let result = async {
                            let (revision, active) = b.advance(&due).await?;
                            if active && handle.snapshot().pause_requested {
                                b.pause(&due.id, &revision).await
                            } else {
                                Ok(revision)
                            }
                        }
                        .await;
                        Completed::Mission {
                            due,
                            outcome: result,
                        }
                    });
                }
            }
        }
        while workers.len() < PARALLEL {
            let view = c.snapshot();
            if view.closed || view.suspended {
                break;
            }
            let (job, deadline) = self.backend.take(!*local).await?;
            expiry = earlier(expiry, deadline);
            let Some(job) = job else { break };
            let id = job.id.clone();
            if !c.change("job_started", &id, "", |s| {
                s.active.push(id.clone());
                true
            }) {
                break;
            }
            *local |= job.local;
            let backend = self.backend.clone();
            workers.spawn(async move {
                let local = job.local;
                Completed::Turn {
                    id,
                    local,
                    outcome: backend.execute(job).await,
                }
            });
        }
        if let Some(at) = expiry {
            let timer = Duration::from_secs(at.saturating_sub(now()).clamp(1, 60) as u64);
            wait = Some(wait.map_or(timer, |w| w.min(timer)));
        }
        Ok(wait)
    }

    /// The sole pump is owned by the profile lifetime, independent of clients.
    pub async fn run(self) {
        let c = &self.control;
        let mut workers = JoinSet::new();
        let mut local = false;
        let mut last = None;
        let mut mission_after = Instant::now() + Duration::from_millis(450);
        c.0.wake.notified().await;
        loop {
            if c.snapshot().closed {
                break;
            }
            let delay = match self
                .launch(&mut workers, &mut local, last.as_deref(), mission_after)
                .await
            {
                Ok(delay) => delay,
                Err(code) => {
                    c.change("scheduler_error", "", "", |s| {
                        s.issue = Some(code);
                        true
                    });
                    Some(Duration::from_secs(4))
                }
            };
            let timer = async {
                if let Some(delay) = delay {
                    tokio::time::sleep(delay).await
                } else {
                    std::future::pending::<()>().await
                }
            };
            tokio::select! {
                _=c.0.wake.notified()=>{},
                _=timer=>{},
                joined=workers.join_next(),if !workers.is_empty()=>{
                    match joined{
                        Some(Ok(Completed::Turn{id,local:here,outcome}))=>{
                            local&=!here;
                            c.change("job_settled",&id,"",|s|{s.active.retain(|x|x!=&id);s.issue=outcome.err();true});
                        },
                        Some(Ok(Completed::Mission{due,outcome}))=>{
                            last=Some(due.id.clone());local=false;
                            mission_after=Instant::now()+Duration::from_millis(600);
                            let revision=outcome.as_deref().unwrap_or(&due.revision);
                            c.change("mission_settled",&due.id,revision,|s|{
                                s.running=None;s.pause_requested=false;
                                if let Err(ref code)=outcome{s.blocked.insert(due.id.clone(),(due.revision.clone(),code.clone()));}
                                else{s.blocked.remove(&due.id);}
                                true
                            });
                        },
                        _=>{c.change("scheduler_error","","",|s|{s.issue=Some("HOST_WORKER_LOST".into());s.suspended=true;true});}
                    }
                }
            }
        }
        workers.shutdown().await;
    }
}
