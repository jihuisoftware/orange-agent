mod digests;
mod lifecycle;
mod missions;
use orange_agent_host::{
    ipc::{self, Command, Request, Response, VERSION},
    journal::fingerprint,
};
use orange_desktop_bridge::api::{host, owned_node::OwnedDevice, studio};
use orange_desktop_bridge::{DaemonDigest, DigestOffer};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    fs,
    io::{self, Read},
    os::unix::fs::{MetadataExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{
    net::{UnixListener, UnixStream},
    sync::{Mutex, Semaphore, watch},
};
use uuid::Uuid;

type Result<T> = std::result::Result<T, String>;
fn transport(_: impl std::fmt::Debug) -> String {
    "IPC_UNAVAILABLE".into()
}
fn code(e: host::BridgeError) -> String {
    e.code
}
fn id() -> String {
    Uuid::new_v4().to_string()
}
fn ticket() -> String {
    format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple())
}
fn reject() -> String {
    "APPROVAL_INVALID".into()
}

struct Listener {
    path: PathBuf,
    ino: u64,
    socket: UnixListener,
}
impl Listener {
    fn bind(path: PathBuf) -> Result<Self> {
        // The Runtime journal lock must already be held. Never unlink a
        // live socket or any other kind of entry, including a symlink.
        if fs::symlink_metadata(&path).is_ok() {
            ipc::verify_socket(&path).map_err(transport)?;
            match std::os::unix::net::UnixStream::connect(&path) {
                Err(e) if e.kind() == io::ErrorKind::ConnectionRefused => {
                    fs::remove_file(&path).map_err(transport)?
                }
                _ => return Err("HOST_BUSY".into()),
            }
        }
        let socket = UnixListener::bind(&path).map_err(transport)?;
        fs::set_permissions(&path, fs::Permissions::from_mode(0o600)).map_err(transport)?;
        ipc::verify_socket(&path).map_err(transport)?;
        Ok(Self {
            ino: path.symlink_metadata().map_err(transport)?.ino(),
            path,
            socket,
        })
    }
}
impl Drop for Listener {
    fn drop(&mut self) {
        if ipc::verify_socket(&self.path).is_ok()
            && self
                .path
                .symlink_metadata()
                .is_ok_and(|m| m.ino() == self.ino)
        {
            let _ = fs::remove_file(&self.path);
        }
    }
}

struct Offer {
    job: Uuid,
    target: String,
    text: String,
    limit: u32,
    codex: bool,
    expires: Instant,
}
struct Renewal {
    job: String,
    nonce: String,
    target: String,
    expires: Instant,
}
struct Grant {
    job: String,
    may_cancel: bool,
    expires: Instant,
}
// Receipts live only in this daemon incarnation. Do not retain plaintext
// tickets, prompts or outputs after the single approved dispatch.
struct Receipt {
    job: String,
    expires: Instant,
}

#[derive(Default)]
struct ModelSlot {
    model: Option<String>,
    instance: Option<String>,
    managed: bool,
    auto_sleep: bool,
    uncertain: bool,
}
impl ModelSlot {
    fn info(&self) -> Value {
        let state = match (self.managed, self.uncertain, self.model.is_some()) {
            (_, true, _) => "unconfirmed",
            (true, false, true) => "ready",
            (true, false, false) => "idle",
            (false, false, true) => "attached",
            (false, false, false) => "absent",
        };
        json!({"state":state,"instance_id":self.instance})
    }
}

struct State {
    handle: String,
    instance: String,
    local: Mutex<ModelSlot>,
    // Serialize model transitions with the interval between a final review
    // check and the durable enqueue, never with a long-poll reader.
    admission: Mutex<()>,
    receipts: Mutex<HashMap<String, Receipt>>,
    owned: bool,
    delegation: bool,
    missions: bool,
    step: Mutex<Option<missions::Step>>,
    plans: Mutex<HashMap<String, missions::Preview>>,
    offers: Mutex<HashMap<String, Offer>>,
    renewal: Mutex<Option<Renewal>>,
    digests: Mutex<HashMap<String, DigestOffer>>,
    calendar: std::sync::atomic::AtomicBool,
    grants: Mutex<HashMap<String, Grant>>,
    closing: std::sync::atomic::AtomicBool,
    shutdown: watch::Sender<bool>,
}
struct Target {
    key: String,
    name: String,
    local: Option<String>,
    peer: Option<OwnedDevice>,
    network_review: Option<String>,
    available: bool,
    context: u32,
    directory: Value,
}
impl Target {
    fn check_limit(&self, text: &str, limit: u32) -> Result<()> {
        if text
            .trim()
            .len()
            .saturating_add(limit as usize)
            .saturating_add(64)
            > self.context as usize
        {
            return Err("CHAT_LIMIT".into());
        }
        Ok(())
    }
}
impl State {
    fn model_info(&self) -> Value {
        self.local
            .try_lock()
            .map(|slot| slot.info())
            .unwrap_or_else(|_| json!({"state":"changing"}))
    }
    async fn release(&self, expected: Option<&str>) -> Result<Value> {
        let _gate = self.try_admit()?;
        let mut slot = self.local.lock().await;
        let id = slot
            .instance
            .clone()
            .filter(|_| slot.managed && !slot.uncertain)
            .ok_or_else(reject)?;
        if expected.is_some_and(|pin| pin != id) {
            return Err("MODEL_CHANGED".into());
        }
        let mut offers = self.offers.lock().await;
        let mut renewal = self.renewal.lock().await;
        let local_review = renewal
            .as_ref()
            .is_some_and(|pin| pin.target.starts_with("local-") && pin.expires > Instant::now());
        if expected.is_none()
            && (local_review
                || self
                    .plans
                    .lock()
                    .await
                    .values()
                    .any(|v| v.until > Instant::now())
                || self
                    .digests
                    .lock()
                    .await
                    .values()
                    .any(|d| d.target().starts_with("local-") && d.expires() > Instant::now())
                || offers.values().any(|offer| {
                    offer.target.starts_with("local-") && offer.expires > Instant::now()
                }))
        {
            return Err("REVIEW_PENDING".into());
        }
        match host::release_idle_model(self.handle.clone(), id, expected.is_none()).await {
            Ok(true) => {
                slot.instance = None;
                slot.auto_sleep = expected.is_none();
                self.plans.lock().await.clear();
                self.digests
                    .lock()
                    .await
                    .retain(|_, d| !d.target().starts_with("local-"));
                slot.model = None;
                offers.retain(|_, o| !o.target.starts_with("local-"));
                if local_review {
                    renewal.take();
                }
                Ok(slot.info())
            }
            Ok(false) => Err("MODEL_BUSY".into()),
            Err(err) => {
                slot.uncertain = true;
                slot.model = None;
                Err(code(err))
            }
        }
    }

    async fn wake(&self) -> Result<Value> {
        let _gate = self.try_admit()?;
        self.wake_locked().await
    }
    async fn wake_locked(&self) -> Result<Value> {
        let mut slot = self.local.lock().await;
        if !slot.managed || slot.uncertain || slot.instance.is_some() {
            return Err(reject());
        }
        slot.uncertain = true;
        let (model, instance) = start_managed(&self.handle).await?;
        slot.instance = Some(instance);
        slot.auto_sleep = false;
        slot.model = Some(model);
        slot.uncertain = false;
        Ok(slot.info())
    }

    async fn targets(&self, include_owned: bool) -> Result<Vec<Target>> {
        if include_owned && !self.owned {
            return Err("OWNED_DISABLED".into());
        }
        let model = self
            .local
            .try_lock()
            .map_err(|_| "MODEL_BUSY")?
            .model
            .clone();
        let list = studio::studio_model_directory_v2(self.handle.clone(), model, include_owned)
            .await
            .map_err(code)?;
        let mut targets = Vec::new();
        for opt in list {
            let (key, name) = if let Some(d) = &opt.device {
                if opt.availability == "link_pending" {
                    continue;
                }
                let path = opt.path_label.as_deref().ok_or_else(reject)?;
                let pin = opt.network_review.as_deref().unwrap_or("");
                (
                    format!(
                        "peer-{}",
                        fingerprint(&[
                            &d.peer,
                            &d.device,
                            &d.endpoint,
                            &d.model_sha256,
                            &d.backend,
                            pin
                        ])
                    ),
                    format!("{} · {} · {}", path, d.endpoint, d.model_sha256),
                )
            } else {
                (
                    format!("local-{}", opt.model_sha256),
                    format!("本机 · {}", opt.model_sha256),
                )
            };
            // Project the same public identity and capacity as the workbench.
            // No credentials, authorization tickets or request text.
            let directory = json!({
                "model_sha256":opt.model_sha256,"context_tokens":opt.context_tokens,
                "availability":opt.availability,"latency_ms":opt.latency_ms,"free_mib":opt.free_mib,
                "recommended":opt.recommended,"path_label":opt.path_label,"network_review":opt.network_review,
                "device":opt.device.as_ref().map(|d|json!({
                    "peer":d.peer,"device":d.device,"endpoint":d.endpoint,"state":d.state,
                    "backend":d.backend,"model_sha256":d.model_sha256
                }))
            });
            targets.push(Target {
                key,
                name,
                context: opt.context_tokens,
                directory,
                local: opt.local_model_id,
                peer: opt.device,
                network_review: opt.network_review,
                available: opt.availability == "idle",
            });
        }
        Ok(targets)
    }
    async fn target(&self, key: &str) -> Result<Target> {
        self.targets(key.starts_with("peer-"))
            .await?
            .into_iter()
            .find(|r| r.key == key && r.available)
            .ok_or_else(|| "MODEL_CHANGED".into())
    }
    async fn jobs(&self) -> Result<Vec<studio::StudioJob>> {
        Ok(studio::studio_jobs(self.handle.clone())
            .await
            .map_err(code)?
            .into_iter()
            .filter(|j| j.project == "personal")
            .collect())
    }
    async fn job(&self, id: &str) -> Result<studio::StudioJob> {
        self.jobs()
            .await?
            .into_iter()
            .find(|j| j.id == id)
            .ok_or_else(|| "JOB_UNAVAILABLE".into())
    }
    async fn renewal_target(&self, job: &studio::StudioJob) -> Result<Target> {
        if job.phase != "paused"
            || job.issue.as_deref() != Some("APPROVAL_EXPIRED")
            || job.ordinal != 1
            || job.after.is_some()
            || (job.device && !self.owned)
        {
            return Err(reject());
        }
        let room = studio::open_studio_session(self.handle.clone(), job.session.clone())
            .await
            .map_err(code)?;
        if room.head.project_id != "personal"
            || room.head.archived
            || room.head.unconfirmed
            || !room.turns.is_empty()
        {
            return Err(reject());
        }
        let prefs = room.preferences.ok_or_else(reject)?;
        self.targets(job.device)
            .await?
            .into_iter()
            .find(|target| {
                target.available
                    && match (&prefs.device, &target.peer) {
                        (None, None) => {
                            !job.device && target.local.as_deref() == Some(job.model.as_str())
                        }
                        (Some(saved), Some(now)) => {
                            job.device
                                && saved.peer == now.peer
                                && saved.device == now.device
                                && saved.backend == now.backend
                                && saved.endpoint == now.endpoint
                                && saved.model_sha256 == now.model_sha256
                                && now.model_sha256 == job.model
                        }
                        _ => false,
                    }
            })
            .ok_or_else(|| "MODEL_CHANGED".into())
    }

    async fn preview_renewal(&self, job: String) -> Result<Value> {
        let _gate = self.admit().await?;
        let entry = self.job(&job).await?;
        let route = self.renewal_target(&entry).await?;
        let expires = Instant::now() + Duration::from_secs(90);
        let view = studio::review_queue_renewal(self.handle.clone(), job.clone())
            .await
            .map_err(code)?;
        if view.id != job
            || view.session != entry.session
            || view.project != "personal"
            || view.device != entry.device
            || view.model != entry.model
            || view.ordinal != 1
            || !view.history.is_empty()
            || view.protocol != "chat_completions"
            || view.after.is_some()
        {
            studio::discard_queue_renewal(self.handle.clone(), view.ticket)
                .await
                .map_err(code)?;
            return Err(reject());
        }
        let output = json!({"job":job,"ticket":view.ticket,"target":route.key,"name":route.name,
            "text":view.input,"limit":view.output_limit,"codex":view.codex,"priority":view.priority,
            "expires_unix":view.expires_unix});
        *self.renewal.lock().await = Some(Renewal {
            job,
            nonce: view.ticket,
            target: route.key,
            expires,
        });
        Ok(output)
    }

    async fn approve_renewal(&self, job: String, ticket: String) -> Result<Value> {
        let _gate = self.admit().await?;
        let pin = self
            .renewal
            .lock()
            .await
            .take_if(|r| r.nonce == ticket && r.job == job)
            .ok_or_else(reject)?;
        let route = self.renewal_target(&self.job(&job).await?).await?;
        if pin.target != route.key || pin.expires <= Instant::now() {
            return Err(reject());
        }
        studio::approve_queue_renewal(self.handle.clone(), ticket)
            .await
            .map_err(code)?;
        Ok(json!({"job":job}))
    }

    async fn check_device(&self, job: String) -> Result<Value> {
        if !self.owned {
            return Err("OWNED_DISABLED".into());
        }
        let entry = self.job(&job).await?;
        if !entry.device || entry.phase != "unknown" {
            return Err(reject());
        }
        let h = self.handle.clone();
        let room = studio::open_studio_session(h.clone(), entry.session.clone())
            .await
            .map_err(code)?;
        if room.head.project_id != "personal"
            || !room.head.unconfirmed
            || room.head.archived
            || room.pending_peer.is_none()
            || room.head.turn_count + 1 != entry.ordinal
        {
            return Err(reject());
        }
        // Only the original remote task can resolve the reserved turn. Never
        // call preview, confirm, cancel or enqueue on this path.
        studio::sync_studio_device(h, entry.session, room.head.revision, false)
            .await
            .map_err(code)?;
        let current = self.job(&job).await?;
        Ok(json!({"job":job,"phase":current.phase}))
    }

    async fn handle(&self, instance: Option<&str>, cmd: Command) -> Result<Value> {
        if !matches!(cmd, Command::Status | Command::Redeem { .. })
            && instance != Some(self.instance.as_str())
        {
            return Err("STALE_INSTANCE".into());
        }
        if self.closing.load(std::sync::atomic::Ordering::Acquire) {
            return Err("SERVICE_STOPPING".into());
        }
        let h = self.handle.clone();
        match cmd {
            Command::Status | Command::Changes { .. } => {
                let (after, ms) = if let Command::Changes { after, wait_ms } = cmd {
                    (after, wait_ms.min(15000))
                } else {
                    (0, 0)
                };
                let frame = host::watch_host_activity(h, after.to_string(), ms)
                    .await
                    .map_err(code)?;
                let rows=self.jobs().await?.into_iter().map(|j|json!({"id":j.id,"priority":j.priority,"phase":j.phase,"model":j.model,"device":j.device,"codex":j.codex,"issue":j.issue,"limit":j.output_limit})).collect::<Vec<_>>();
                Ok(
                    json!({"sequence":frame.sequence,"reset":frame.reset,"suspended":frame.suspended,
                    "active":frame.active_jobs,"mission_running":frame.running_id.is_some(),
                    "blocked":frame.blocked.len(),"scheduler_issue":frame.issue.is_some(),"jobs":rows,"local":self.model_info(),"owned":self.owned,"delegation":self.delegation,"missions":self.missions}),
                )
            }
            command @ (Command::PreviewMission { .. }
            | Command::PreviewDeviceMission { .. }
            | Command::ReviewMissionStep { .. }
            | Command::ConfirmMissionStep { .. }
            | Command::SyncMissionStep { .. }
            | Command::DelegateMission { .. }
            | Command::DelegatedMissions {}
            | Command::InspectMission { .. }
            | Command::ControlMission { .. }) => self.mission(command).await,
            Command::PrepareDigestInbox {} => DaemonDigest::inbox(h, true).await.map_err(code),
            Command::DigestFiles {} => DaemonDigest::inbox(h, false).await.map_err(code),
            Command::Digests {} => DaemonDigest::list(h).await.map_err(code),
            Command::PreviewDigest { schedule } => self.preview_digest(schedule).await,
            Command::ApproveDigest { ticket } => self.approve_digest(ticket).await,
            Command::ControlDigest {
                id,
                revision,
                action,
            } => {
                let resuming = action == "resume";
                let _gate = if resuming {
                    Some(self.admit().await?)
                } else {
                    None
                };
                DaemonDigest::control(h, id, revision, action)
                    .await
                    .map_err(code)?;
                if resuming {
                    self.calendar
                        .store(true, std::sync::atomic::Ordering::Release);
                }
                Ok(Value::Null)
            }
            Command::WakeModel {} => self.wake().await,
            Command::ReleaseModel { instance_id } => self.release(Some(&instance_id)).await,
            Command::PreviewRenewal { job } => self.preview_renewal(job).await,
            Command::ApproveRenewal { job, ticket } => self.approve_renewal(job, ticket).await,
            Command::CheckDevice { job } => self.check_device(job).await,
            Command::Receipt { ticket } => {
                let job = self
                    .receipts
                    .lock()
                    .await
                    .get(&fingerprint(&[&ticket]))
                    .filter(|r| r.expires > Instant::now())
                    .map(|r| r.job.clone());
                if let Some(job) = job {
                    self.job(&job).await?;
                    Ok(json!({"job":job}))
                } else {
                    Ok(json!({"job":null}))
                }
            }
            Command::Models { include_owned } => {
                let targets = self
                    .targets(include_owned)
                    .await?
                    .into_iter()
                    .map(|r| json!({"target":r.key,"name":r.name,"available":r.available,"directory":r.directory}))
                    .collect::<Vec<_>>();
                Ok(json!(targets))
            }
            Command::Preview {
                target,
                text,
                limit,
                codex,
            } => {
                if text.trim().is_empty()
                    || text.len() > 3000
                    || text.contains('\0')
                    || !matches!(limit, 64 | 128 | 256 | 512)
                {
                    return Err(reject());
                }
                let _gate = self.admit().await?;
                let route = self.target(&target).await?;
                route.check_limit(&text, limit)?;
                let mut pending = self.offers.lock().await;
                pending.retain(|_, o| o.expires > Instant::now());
                if pending.len() >= 12 {
                    return Err("REVIEW_LIMIT".into());
                }
                let key = ticket();
                let job = Uuid::new_v4();
                let preview = json!({"ticket":key,"job":job.to_string(),"name":route.name,"target":target,"text":text,"limit":limit,"codex":codex,"valid_seconds":90});
                pending.insert(
                    key,
                    Offer {
                        job,
                        target,
                        text,
                        limit,
                        codex,
                        expires: Instant::now() + Duration::from_secs(90),
                    },
                );
                Ok(preview)
            }
            Command::Discard { ticket } => {
                self.offers.lock().await.remove(&ticket);
                self.plans.lock().await.remove(&ticket);
                self.discard_step(&ticket).await?;
                self.digests.lock().await.remove(&ticket);
                let mut renewal = self.renewal.lock().await;
                if renewal.as_ref().is_some_and(|pin| pin.nonce == ticket) {
                    renewal.take();
                    studio::discard_queue_renewal(h, ticket)
                        .await
                        .map_err(code)?;
                }
                Ok(Value::Null)
            }
            Command::Confirm { ticket } => {
                let _gate = self.admit().await?;
                let offer = self
                    .offers
                    .lock()
                    .await
                    .remove(&ticket)
                    .ok_or_else(reject)?;
                if offer.expires <= Instant::now() {
                    return Err(reject());
                }
                let route = self.target(&offer.target).await?;
                route.check_limit(&offer.text, offer.limit)?;
                if offer.expires <= Instant::now() {
                    return Err(reject());
                }
                let job = orange_desktop_bridge::DaemonTurn {
                    job: offer.job,
                    expires: offer.expires,
                    text: offer.text,
                    model: route.local,
                    peer: route.peer,
                    network_review: route.network_review,
                    limit: offer.limit,
                    codex: offer.codex,
                }
                .enqueue(h)
                .await
                .map_err(code)?;
                let mut receipts = self.receipts.lock().await;
                if receipts.len() >= 256
                    && let Some(key) = receipts
                        .iter()
                        .min_by_key(|(_, r)| r.expires)
                        .map(|(k, _)| k.clone())
                {
                    receipts.remove(&key);
                }
                receipts.insert(
                    fingerprint(&[&ticket]),
                    Receipt {
                        job: job.clone(),
                        expires: Instant::now() + Duration::from_secs(900),
                    },
                );
                Ok(json!({"job":job}))
            }
            Command::Answer { job } => {
                let j = self.job(&job).await?;
                if j.phase != "done" || j.ordinal == 0 {
                    return Err("RESULT_NOT_COMMITTED".into());
                }
                let room = studio::open_studio_session(h, j.session)
                    .await
                    .map_err(code)?;
                if room.head.project_id != "personal" {
                    return Err(reject());
                }
                let turn = room
                    .turns
                    .get((j.ordinal - 1) as usize)
                    .ok_or_else(reject)?;
                if self.job(&job).await?.phase != "done" {
                    return Err(reject());
                }
                Ok(json!({"job":job,"answer":turn.answer}))
            }
            Command::Control { job, action } => {
                self.job(&job).await?;
                if !matches!(
                    action.as_str(),
                    "pause" | "resume" | "cancel" | "prioritize" | "normal"
                ) {
                    return Err(reject());
                }
                studio::control_studio_job(h, job, action)
                    .await
                    .map_err(code)?;
                Ok(Value::Null)
            }
            Command::Suspend | Command::Resume => {
                let _gate = self.admit().await?;
                let action = if matches!(cmd, Command::Suspend) {
                    "suspend"
                } else {
                    "resume"
                };
                host::control_host_dispatch(h, action.into(), None, None)
                    .await
                    .map_err(code)?;
                Ok(Value::Null)
            }
            Command::Grant { job, may_cancel } if self.delegation => {
                self.job(&job).await?;
                let mut grants = self.grants.lock().await;
                grants.retain(|_, g| g.job != job && g.expires > Instant::now());
                if grants.len() >= 8 {
                    return Err("GRANT_LIMIT".into());
                }
                let token = ticket();
                grants.insert(
                    token.clone(),
                    Grant {
                        job,
                        may_cancel,
                        expires: Instant::now() + Duration::from_secs(300),
                    },
                );
                Ok(json!({"ticket":token,"valid_seconds":300,"may_cancel":may_cancel}))
            }
            Command::Withdraw { job } => {
                self.grants.lock().await.retain(|_, g| g.job != job);
                Ok(Value::Null)
            }
            Command::Redeem { ticket, action } if self.delegation => {
                let mut grants = self.grants.lock().await;
                let g = grants
                    .get(&ticket)
                    .filter(|g| g.expires > Instant::now())
                    .ok_or_else(reject)?;
                let j = self.job(&g.job).await?;
                if g.expires <= Instant::now() {
                    return Err(reject());
                }
                match action.as_str() {
                    "status" => Ok(json!({"phase":j.phase})),
                    "cancel" if g.may_cancel => {
                        grants.remove(&ticket);
                        studio::control_studio_job(h, j.id, "cancel".into())
                            .await
                            .map_err(code)?;
                        Ok(json!({"requested":true}))
                    }
                    _ => Err(reject()),
                }
            }
            Command::Shutdown => self.request_stop().await,
            _ => Err(reject()),
        }
    }
    // This is the only endpoint suitable for a user-supplied private
    // tunnel. It never accepts an owner frame or returns a host identifier.
    async fn delegated(&self, mut s: UnixStream) -> io::Result<()> {
        ipc::verify_peer(&s)?;
        let cmd: Command =
            tokio::time::timeout(Duration::from_secs(3), ipc::read(&mut s, 512)).await??;
        if !matches!(cmd, Command::Redeem { .. }) {
            return Err(ipc::forbidden());
        }
        let reply = self.handle(None, cmd).await.map_err(|_| ipc::forbidden())?;
        tokio::time::timeout(Duration::from_secs(3), ipc::write(&mut s, &reply, 256)).await?
    }

    async fn serve(&self, mut s: UnixStream) -> io::Result<()> {
        ipc::verify_peer(&s)?;
        let req: Request =
            tokio::time::timeout(Duration::from_secs(3), ipc::read(&mut s, ipc::MAX_REQUEST))
                .await??;
        if req.version != VERSION
            || Uuid::parse_str(&req.id).is_err()
            || matches!(req.command, Command::Redeem { .. })
        {
            return Err(ipc::forbidden());
        }
        let shutdown = matches!(req.command, Command::Shutdown);
        let result = self.handle(req.instance.as_deref(), req.command).await;
        let stopping = shutdown && result.is_ok();
        let (error, value) = match result {
            Ok(v) => (None, v),
            Err(e) => (Some(e), Value::Null),
        };
        let response = Response {
            version: VERSION,
            id: req.id,
            instance: self.instance.clone(),
            error,
            value,
        };
        let sent = tokio::time::timeout(
            Duration::from_secs(3),
            ipc::write(&mut s, &response, ipc::MAX_RESPONSE),
        )
        .await;
        if stopping {
            self.shutdown.send_replace(true);
        }
        sent?
    }
}
#[cfg(target_os = "macos")]
async fn managed(profile: &Path, handle: &str) -> Result<(String, String)> {
    let app = std::env::var_os("ORANGE_AGENTD_APP").ok_or_else(|| "APP_REQUIRED".to_string())?;
    let app = PathBuf::from(app);
    if !app.is_absolute() || app.canonicalize().map_err(transport)? != app {
        return Err(reject());
    }
    let system = std::process::Command::new("/usr/bin/sw_vers")
        .arg("-productVersion")
        .env_clear()
        .output()
        .map_err(transport)?;
    if !system.status.success() {
        return Err(transport(()));
    }
    let mut version = String::from_utf8(system.stdout)
        .map_err(transport)?
        .trim()
        .to_owned();
    if version.matches('.').count() == 1 {
        version.push_str(".0");
    }
    let service = host::configure_model_service(
        handle.into(),
        app.join("Contents").to_str().ok_or_else(reject)?.into(),
        profile
            .join("engine-ipc")
            .to_str()
            .ok_or_else(reject)?
            .into(),
        version,
    )
    .await
    .map_err(code)?;
    if !service.installed {
        return Err("MODEL_NOT_INSTALLED".into());
    }
    start_managed(handle).await
}
async fn start_managed(handle: &str) -> Result<(String, String)> {
    let started =
        host::start_model_service(handle.into(), format!("model-{}", Uuid::new_v4().simple()))
            .await
            .map_err(code)?;
    let model = host::current_model_connection(handle.into())
        .await
        .map_err(code)?;
    Ok((model.model_id, started.instance_id.ok_or_else(reject)?))
}
#[cfg(not(target_os = "macos"))]
async fn managed(_profile: &Path, _handle: &str) -> Result<(String, String)> {
    Err("MODEL_PLATFORM_UNAVAILABLE".into())
}

async fn listen(profile: &Path, handle: &str, options: &[String]) -> Result<()> {
    let flag = |name: &str| options.iter().any(|s| s == name);
    if options.iter().any(|s| {
        !matches!(
            s.as_str(),
            "--local" | "--owned" | "--delegation" | "--missions" | "--managed"
        )
    }) {
        return Err(reject());
    }
    let listener = Listener::bind(ipc::socket(profile).map_err(transport)?)?;
    let delegated = flag("--delegation")
        .then(|| Listener::bind(profile.join("task.sock")))
        .transpose()?;
    let guest_slots = Arc::new(Semaphore::new(4));
    if flag("--local") && flag("--managed") {
        return Err(reject());
    }
    let mut owned_instance = None;
    let local = if flag("--managed") {
        let (model, instance) = managed(profile, handle).await?;
        owned_instance = Some(instance);
        Some(model)
    } else if flag("--local") {
        let connected = host::connect_local_model(
            handle.to_owned(),
            profile
                .join("service")
                .to_str()
                .ok_or_else(reject)?
                .to_string(),
        )
        .await
        .map_err(code)?;
        Some(connected.model_id)
    } else {
        None
    };
    if flag("--missions") {
        if local.is_none() && !flag("--owned") {
            return Err("LOCAL_MODEL_REQUIRED".into());
        }
        orange_desktop_bridge::DaemonMission::enable(handle.to_owned(), flag("--owned"))
            .await
            .map_err(code)?;
        if local.is_some() {
            host::control_host_dispatch(handle.to_owned(), "missions_on".into(), None, None)
                .await
                .map_err(code)?;
        }
    }
    let (shutdown, mut stopping) = watch::channel(false);
    let state = Arc::new(State {
        handle: handle.to_owned(),
        local: Mutex::new(ModelSlot {
            model: local,
            instance: owned_instance,
            managed: flag("--managed"),
            auto_sleep: false,
            uncertain: false,
        }),
        admission: Mutex::default(),
        receipts: Mutex::default(),
        instance: id(),
        owned: flag("--owned"),
        delegation: flag("--delegation"),
        shutdown,
        closing: Default::default(),
        missions: flag("--missions"),
        step: Mutex::default(),
        plans: Mutex::default(),
        offers: Mutex::default(),
        renewal: Mutex::default(),
        digests: Mutex::default(),
        calendar: std::sync::atomic::AtomicBool::new(true),
        grants: Mutex::default(),
    });
    let capacity = Arc::new(Semaphore::new(16));
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        .map_err(transport)?;
    let mut sweep = tokio::time::interval(Duration::from_secs(10));
    let mut calendar = tokio::time::interval(Duration::from_secs(5));
    calendar.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let timer_slot = Arc::new(Semaphore::new(1));
    println!("orange-agentd ready v{VERSION}");
    loop {
        tokio::select! {
            biased;
            _=stopping.changed()=>break,
            _=term.recv()=>break,
            _=tokio::signal::ctrl_c()=>break,
            _=calendar.tick()=>{
                if state.calendar.load(std::sync::atomic::Ordering::Acquire) && let Ok(permit)=timer_slot.clone().try_acquire_owned(){
                    let actor=state.clone();
                    tokio::spawn(async move {
                        let _permit=permit;
                        if actor.digest_tick().await.is_err(){
                            eprintln!("orange-agentd: periodic summary check unavailable");
                        }
                    });
                }
            },
            _=sweep.tick()=>{
                state.digests.lock().await.retain(|_,v|v.expires()>Instant::now());
                state.receipts.lock().await.retain(|_,v|v.expires>Instant::now());
                state.offers.lock().await.retain(|_,v|v.expires>Instant::now());
                state.grants.lock().await.retain(|_,v|v.expires>Instant::now());
                if state.local.try_lock().is_ok_and(|m|m.instance.is_some() && !m.uncertain){
                    let actor=state.clone();
                    tokio::spawn(async move {
                        if let Err(e)=actor.release(None).await && !matches!(e.as_str(),"MODEL_BUSY"|"REVIEW_PENDING"|"APPROVAL_INVALID"){
                            eprintln!("orange-agentd: model release unconfirmed");
                        }
                    });
                }
            },
            guest=async {
                match &delegated {
                    Some(l) => l.socket.accept().await,
                    None => std::future::pending().await,
                }
            }=>{
                let (socket,_)=guest.map_err(transport)?;
                let Ok(permit)=guest_slots.clone().try_acquire_owned() else{continue};
                let actor=state.clone();
                tokio::spawn(async move{let _permit=permit;let _=actor.delegated(socket).await;});
            },
            client=listener.socket.accept()=>{
                let (socket,_)=client.map_err(transport)?;
                let Ok(permit)=capacity.clone().try_acquire_owned() else{continue};
                let actor=state.clone();
                tokio::spawn(async move{let _permit=permit;let _=actor.serve(socket).await;});
            },
        }
    }
    drop(delegated);
    drop(listener);
    let _gate = state.admission.lock().await;
    if let Some(instance) = state.local.lock().await.instance.take() {
        host::stop_model_service(handle.to_owned(), instance)
            .await
            .map_err(code)?;
    }
    Ok(())
}

pub async fn run() -> Result<()> {
    let args = std::env::args().skip(1).collect::<Vec<_>>();
    let [action, path, opts @ ..] = args.as_slice() else {
        return Err("usage: orange-agentd serve|health|stop|client|redeem PRIVATE_PROFILE".into());
    };
    let root = Path::new(path);
    ipc::socket(root).map_err(transport)?;
    if action == "health" && opts.is_empty() {
        return lifecycle::health(root).await;
    }
    if action == "stop"
        && let [owner] = opts
    {
        return lifecycle::stop(root, owner).await;
    }
    if action == "serve" {
        let host = host::initialize_host(path.clone()).map_err(code)?;
        let result = listen(root, &host.handle, opts).await;
        host::close_host(host.handle).map_err(code)?;
        result
    } else if matches!(action.as_str(), "client" | "redeem") && opts.is_empty() {
        #[derive(serde::Deserialize)]
        #[serde(deny_unknown_fields)]
        struct Input {
            instance: Option<String>,
            command: Command,
        }
        let mut body = Vec::new();
        io::stdin()
            .take(ipc::MAX_REQUEST as u64 + 1)
            .read_to_end(&mut body)
            .map_err(transport)?;
        if body.len() > ipc::MAX_REQUEST {
            return Err(reject());
        }
        let input: Input = serde_json::from_slice(&body).map_err(|_| reject())?;
        if action == "redeem" && !matches!(input.command, Command::Redeem { .. }) {
            return Err(reject());
        }
        if action == "redeem" {
            let path = root.join("task.sock");
            ipc::verify_socket(&path).map_err(transport)?;
            let reply = tokio::time::timeout(Duration::from_secs(20), async {
                let mut conn = UnixStream::connect(&path).await?;
                ipc::verify_peer(&conn)?;
                ipc::write(&mut conn, &input.command, 512).await?;
                ipc::read::<Value>(&mut conn, 256).await
            })
            .await
            .map_err(transport)?
            .map_err(transport)?;
            println!("{}", reply);
        } else {
            let response = ipc::exchange(root, input.instance, input.command)
                .await
                .map_err(transport)?;
            println!("{}", serde_json::to_string(&response).map_err(transport)?);
        }
        Ok(())
    } else {
        Err("invalid action".into())
    }
}
