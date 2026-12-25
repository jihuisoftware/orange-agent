//! Exercise the actual scheduler and durable queue with no Flutter or device.
//! A tiny deterministic text operation is the executor for this boundary test.
use orange_agent_host::{
    journal::{self, Claim, Submission},
    scheduler::{Backend, Command, Control, Due, Outcome, Scheduler},
};
use rusqlite::{Connection, params};
use std::{
    sync::{Arc, Mutex},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs() as i64
}
#[derive(Clone)]
struct TextHost(Arc<Mutex<Connection>>);
impl TextHost {
    fn new() -> Self {
        let db = Connection::open_in_memory().unwrap();
        journal::install(&db).unwrap();
        db.execute_batch("CREATE TABLE processed(id TEXT PRIMARY KEY, result INTEGER NOT NULL)")
            .unwrap();
        Self(Arc::new(Mutex::new(db)))
    }
    fn queue(&self, id: &str, after: Option<&str>) {
        let c = self.0.lock().unwrap();
        c.execute("INSERT INTO studio_sessions_v1 (id,project,revision,title,updated,draft) VALUES(?,'personal','rev','count',1,'one two three')",[id]).unwrap();
        journal::submit(
            &c,
            Submission {
                id,
                session: id,
                project: "personal",
                revision: "rev",
                lane: "local",
                model: "test",
                route: "word-count",
                selection: "{}",
                ordinal: 1,
                priority: false,
                after,
                owner: "client",
                engine: "test",
            },
            now(),
        )
        .unwrap();
    }
}
impl Backend for TextHost {
    async fn take(&self, allow: bool) -> Outcome<(Option<Claim>, Option<i64>)> {
        let mut db = self.0.lock().unwrap();
        let tx = db.transaction().unwrap();
        let job = journal::claim(&tx, "client", now(), allow).unwrap();
        let expiry = journal::next_expiry(&tx).unwrap();
        tx.commit().unwrap();
        Ok((job, expiry))
    }
    async fn execute(&self, claim: Claim) -> Outcome<()> {
        let mut db = self.0.lock().unwrap();
        let tx = db.transaction().unwrap();
        let id = &claim.id;
        let draft: String = tx
            .query_row(
                "SELECT draft FROM studio_sessions_v1 WHERE id=?",
                [id],
                |r| r.get(0),
            )
            .unwrap();
        let request = format!("ticket-{id}");
        assert_eq!(tx.execute("UPDATE studio_jobs_v1 SET request=? WHERE id=? AND phase='running' AND request IS NULL",params![request,id]).unwrap(),1);
        tx.execute(
            "INSERT INTO processed VALUES(?,?)",
            params![id, draft.split_whitespace().count() as i64],
        )
        .unwrap();
        journal::finish(&tx, id, &request, "done").unwrap();
        tx.commit().unwrap();
        Ok(())
    }
    async fn due(&self) -> Outcome<Vec<Due>> {
        Ok(vec![])
    }
    async fn advance(&self, _: &Due) -> Outcome<(String, bool)> {
        unreachable!()
    }
    async fn pause(&self, _: &str, _: &str) -> Outcome<String> {
        unreachable!()
    }
}
#[tokio::test]
async fn tasks_advance_without_a_view_and_reconnect_by_cursor() {
    let backend = TextHost::new();
    backend.queue("first", None);
    backend.queue("second", Some("first"));
    let control = Control::default();
    control.command(Command::Suspend);
    let cursor = control.snapshot().sequence;
    let task = tokio::spawn(Scheduler::new(backend.clone(), control.clone()).run());
    control.wake_queue();
    tokio::time::sleep(Duration::from_millis(40)).await;
    assert_eq!(
        backend
            .0
            .lock()
            .unwrap()
            .query_row("SELECT count(*) FROM processed", [], |r| r.get::<_, i32>(0))
            .unwrap(),
        0
    );
    control.command(Command::Resume);
    // No client is subscribed; no callback advances the second job.
    tokio::time::timeout(Duration::from_secs(4), async {
        loop {
            if control
                .update(cursor)
                .events
                .iter()
                .filter(|e| e.kind == "job_settled")
                .count()
                == 2
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .unwrap();
    for _ in 0..10 {
        control.wake_queue();
    }
    let update = control.update(cursor);
    let ids: Vec<_> = update
        .events
        .iter()
        .filter(|e| e.kind == "job_started")
        .map(|e| e.id.as_str())
        .collect();
    assert_eq!(ids, ["first", "second"]);
    assert!(update.snapshot.active.is_empty());
    let raw = serde_json::to_string(&update).unwrap();
    assert!(!raw.contains("one two three"));
    assert_eq!(
        backend
            .0
            .lock()
            .unwrap()
            .query_row("SELECT sum(result) FROM processed", [], |r| r
                .get::<_, i32>(0))
            .unwrap(),
        6
    );
    control.close();
    task.await.unwrap();
    assert!(!control.command(Command::Resume));
}
#[tokio::test]
async fn missed_history_demands_fresh_snapshot_and_wait_is_race_safe() {
    let control = Control::default();
    for _ in 0..80 {
        control.wake_queue()
    }
    let old = control.update(1);
    assert!(old.reset && old.events.is_empty());
    let seq = old.snapshot.sequence;
    control.command(Command::Suspend);
    let next = control.wait(seq, Duration::from_secs(1)).await;
    assert!(next.snapshot.suspended && !next.reset);
    assert_eq!(next.events.len(), 1);
    assert!(control.update(seq + 8).reset);
    assert!(
        serde_json::from_str::<Command>(
            r#"{"op":"pause_at_boundary","id":"a","revision":"b","approve":true}"#
        )
        .is_err()
    );
}
#[test]
fn old_lease_and_mismatched_revision_never_dispatch() {
    let h = TextHost::new();
    h.queue("x", None);
    let db = h.0.lock().unwrap();
    assert!(
        journal::claim(&db, "other-host", now(), true)
            .unwrap()
            .is_none()
    );
    assert_eq!(journal::active(&db, "x").unwrap().unwrap().0, "paused");
    let proposal = Submission {
        id: "j",
        session: "missing",
        project: "personal",
        revision: "old",
        lane: "local",
        model: "x",
        route: "y",
        selection: "{}",
        ordinal: 1,
        priority: false,
        after: None,
        owner: "test",
        engine: "test",
    };
    assert!(matches!(
        journal::submit(&db, proposal, now()),
        Err(journal::Error::Changed)
    ));
}

#[derive(Clone)]
struct Roles {
    first: Arc<tokio::sync::Notify>,
    release: Arc<tokio::sync::Notify>,
    attempts: Arc<std::sync::atomic::AtomicUsize>,
    checkpoint: Arc<Mutex<String>>,
}
impl Backend for Roles {
    async fn take(&self, _: bool) -> Outcome<(Option<Claim>, Option<i64>)> {
        Ok((None, None))
    }
    async fn execute(&self, _: Claim) -> Outcome<()> {
        unreachable!()
    }
    async fn due(&self) -> Outcome<Vec<Due>> {
        let revision = self.checkpoint.lock().unwrap().clone();
        Ok(if revision == "paused" {
            vec![]
        } else {
            vec![Due {
                id: "agent".into(),
                revision,
                start: 0,
            }]
        })
    }
    async fn advance(&self, m: &Due) -> Outcome<(String, bool)> {
        assert_eq!(&*self.checkpoint.lock().unwrap(), &m.revision);
        self.attempts
            .fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        self.first.notify_one();
        self.release.notified().await;
        *self.checkpoint.lock().unwrap() = "next".into();
        Ok(("next".into(), true))
    }
    async fn pause(&self, id: &str, revision: &str) -> Outcome<String> {
        assert_eq!(id, "agent");
        let mut saved = self.checkpoint.lock().unwrap();
        assert_eq!(revision, *saved);
        *saved = "paused".into();
        Ok(saved.clone())
    }
}
#[tokio::test]
async fn pause_is_revision_bound_and_applies_at_the_next_boundary() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    let roles = Roles {
        first: Default::default(),
        release: Default::default(),
        attempts: Arc::new(AtomicUsize::new(0)),
        checkpoint: Arc::new(Mutex::new("r1".to_owned())),
    };
    let control = Control::default();
    let task = tokio::spawn(Scheduler::new(roles.clone(), control.clone()).run());
    control.command(Command::ObserveMissions { enabled: true });
    tokio::time::timeout(Duration::from_secs(3), roles.first.notified())
        .await
        .unwrap();
    assert!(!control.command(Command::PauseAtBoundary {
        id: "agent".into(),
        revision: "old".into()
    }));
    assert!(control.command(Command::PauseAtBoundary {
        id: "agent".into(),
        revision: "r1".into()
    }));
    let seq = control.snapshot().sequence;
    roles.release.notify_one();
    let settled = control.wait(seq, Duration::from_secs(2)).await;
    assert_eq!(settled.events.last().unwrap().revision, "paused");
    assert!(settled.snapshot.running.is_none());
    assert_eq!(roles.attempts.load(Ordering::Relaxed), 1);
    control.close();
    task.await.unwrap();
}
