// Model transport substitute. Workspace grants, SQLite and file reads are real.
use super::*;
use crate::api::host::{ModelConnectionView, WorkspaceView};
use crate::host::HostRegistry;
use orange_agent_runtime::engine::{ModelFuture, ModelGateway};
use orange_protocol::{local_model::LocalModelIdentity, model::ResponseCandidate};
use std::{
    fs,
    sync::{Arc, Mutex},
};

struct Transport(Arc<Mutex<Vec<GenerateRequest>>>);
impl ModelGateway for Transport {
    fn generate<'a>(
        &'a self,
        req: &'a GenerateRequest,
        _cancel: watch::Receiver<bool>,
    ) -> ModelFuture<'a> {
        Box::pin(async move {
            assert!(req.tools.is_empty());
            self.0.lock().expect("log").push(req.clone());
            Ok(ResponseCandidate {
                response_id: "local".into(),
                text: "sample answer".into(),
                tool_calls: vec![],
                native_usage: None,
                finish_reason: "stop".into(),
            })
        })
    }
}

fn selection(view: WorkspaceView) -> HostWorkspaceRef {
    HostWorkspaceRef {
        workspace_id: view.workspace_id,
        permission_version: view.permission_version,
        session_token: view.session_token.expect("grant"),
    }
}

struct Fixture {
    dir: tempfile::TempDir,
    reg: HostRegistry,
    handle: String,
    scope: HostWorkspaceRef,
    calls: Arc<Mutex<Vec<GenerateRequest>>>,
}
impl Fixture {
    fn new() -> Self {
        let dir = tempfile::tempdir().expect("temp");
        let work = dir.path().join("work");
        fs::create_dir(&work).expect("workspace");
        fs::write(work.join("note.txt"), "orange café\n").expect("file");
        let mut reg = HostRegistry::default();
        let handle = reg
            .initialize(&dir.path().join("data"))
            .expect("initialize")
            .handle;
        let scope = selection(
            reg.authorize_workspace(&handle, "fixture", &work)
                .expect("authorize"),
        );
        let mut f = Self {
            dir,
            reg,
            handle,
            scope,
            calls: Default::default(),
        };
        f.connect();
        f
    }
    fn connect(&mut self) {
        let identity = LocalModelIdentity {
            alias: "test-fixture".into(),
            context_tokens: 4096,
            model_sha256: "a".repeat(64),
            executable_sha256: "b".repeat(64),
        };
        self.reg.current(&self.handle).expect("current").model = Some(runs::ModelConnection {
            view: ModelConnectionView {
                model_id: identity.connection_id().expect("model"),
                display_name: "fixture".into(),
                context_tokens: 4096,
                verification: "test-only".into(),
            },
            identity: Some(identity),
            gateway: std::sync::Arc::new(Transport(self.calls.clone())),
        });
    }
    fn host(&mut self) -> &mut Host {
        self.reg.current(&self.handle).expect("host")
    }
    async fn review(
        &mut self,
        previous: Option<String>,
    ) -> Result<(TextReview, watch::Sender<bool>)> {
        let scope = self.scope.clone();
        let (tx, rx) = watch::channel(false);
        let rev = prepare(
            self.host(),
            scope,
            "note.txt".into(),
            "What is the word?".into(),
            previous,
            rx,
        )
        .await?;
        Ok((rev, tx))
    }
    async fn confirm(&mut self, review: &TextReview, yes: bool) -> Result<TextHistory> {
        let scope = self.scope.clone();
        answer(
            self.host(),
            &scope,
            &review.request_id,
            &review.review_digest,
            yes,
        )
        .await
    }
}
#[tokio::test]
async fn no_dispatch_on_decline_expiry_wrong_model_changed_bytes_or_stale_grant() {
    let mut f = Fixture::new();
    let (a, _tx) = f.review(None).await.expect("preview");
    assert_eq!(a.location, "local-only");
    assert_eq!(a.content, "orange café\n");
    assert!(f.confirm(&a, false).await.is_err());
    assert!(f.confirm(&a, true).await.is_err());
    let (mut b, _tx) = f.review(None).await.expect("preview");
    b.review_digest = "0".repeat(64);
    assert!(f.confirm(&b, true).await.is_err());
    let (c, _tx) = f.review(None).await.expect("preview");
    f.host().txt.as_mut().expect("draft").created -= Duration::from_secs(121);
    assert!(f.confirm(&c, true).await.is_err());
    let (d, _tx) = f.review(None).await.expect("preview");
    f.host().model.as_mut().expect("model").view.model_id = "different".into();
    assert!(f.confirm(&d, true).await.is_err());
    f.connect();
    let (e, _tx) = f.review(None).await.expect("preview");
    let mut foreign = f.scope.clone();
    foreign.session_token = "wrong-session".into();
    assert!(
        answer(f.host(), &foreign, &e.request_id, &e.review_digest, true)
            .await
            .is_err()
    );
    let (g, stop) = f.review(None).await.expect("preview");
    stop.send_replace(true);
    assert!(f.confirm(&g, true).await.is_err());
    let (h, _tx) = f.review(None).await.expect("preview");
    fs::write(f.dir.path().join("work/note.txt"), "modified").expect("changed");
    assert!(f.confirm(&h, true).await.is_err());
    let (i, _tx) = f.review(None).await.expect("preview");
    f.reg
        .revoke_workspace(
            &f.handle,
            &f.scope.workspace_id,
            &f.scope.permission_version,
        )
        .expect("revoke");
    assert!(f.confirm(&i, true).await.is_err());
    assert!(f.calls.lock().expect("calls").is_empty());
}
#[tokio::test]
async fn history_is_ordered_and_unknown_is_never_resubmitted() {
    let mut f = Fixture::new();
    let (a, _tx) = f.review(None).await.expect("preview");
    let first = f.confirm(&a, true).await.expect("approved");
    assert_eq!(first.turns.len(), 1);
    assert!(f.confirm(&a, true).await.is_err());
    assert!(f.review(None).await.is_err());
    let (b, _tx) = f
        .review(Some(a.request_id.clone()))
        .await
        .expect("follow-up");
    assert_eq!(b.history, first.turns);
    let second = f.confirm(&b, true).await.expect("confirm follow-up");
    assert_eq!(second.turns.len(), 2);
    {
        let calls = f.calls.lock().expect("calls");
        assert_eq!(calls.len(), 2);
        assert!(calls[0].messages[1].content.contains("orange café"));
        assert_eq!(calls[1].messages[3].content, first.turns[0].answer);
    }
    let db = journal(f.host()).expect("journal");
    db.execute("UPDATE local_txt_v1 SET uncertain='lost-response'", [])
        .expect("interrupt");
    f.reg.close(&f.handle).expect("exit");
    f.handle = f
        .reg
        .initialize(&f.dir.path().join("data"))
        .expect("reopen")
        .handle;
    f.connect();
    assert!(f.review(Some(b.request_id.clone())).await.is_err());
    f.scope = selection(
        f.reg
            .restore_workspace(&f.handle, &f.scope.workspace_id)
            .expect("restore"),
    );
    let pending = f.review(Some(b.request_id)).await.expect_err("unknown");
    assert_eq!(pending.code, "TXT_UNCONFIRMED");
    assert_eq!(f.calls.lock().expect("calls").len(), 2);
    db.execute("UPDATE local_txt_v1 SET expires=0", [])
        .expect("expire");
    let (fresh, _tx) = f.review(None).await.expect("fresh");
    assert!(fresh.history.is_empty());
}
#[tokio::test]
async fn only_whole_text_within_the_model_context() {
    let mut f = Fixture::new();
    for name in ["a.png", "../note.txt", "/tmp/note.txt", "a.txt\n"] {
        let scope = f.scope.clone();
        let (_tx, rx) = watch::channel(false);
        assert!(
            prepare(f.host(), scope, name.into(), "why?".into(), None, rx)
                .await
                .is_err()
        );
    }
    for data in [
        vec![0xff],
        vec![0],
        vec![b' '; 3],
        vec![b'x'; 4096],
        vec![b'x'; 65537],
    ] {
        fs::write(f.dir.path().join("work/note.txt"), data).expect("write");
        assert!(f.review(None).await.is_err());
    }
    assert!(f.calls.lock().expect("calls").is_empty());
}

struct Suspended(Arc<tokio::sync::Notify>);
impl ModelGateway for Suspended {
    fn generate<'a>(&'a self, _: &'a GenerateRequest, _: watch::Receiver<bool>) -> ModelFuture<'a> {
        Box::pin(async move {
            self.0.notify_one();
            std::future::pending().await
        })
    }
}

#[tokio::test]
async fn cancellation_or_revocation_during_dispatch_never_replays() {
    for revoke in [false, true] {
        let mut f = Fixture::new();
        let started = Arc::new(tokio::sync::Notify::new());
        f.host().model.as_mut().expect("fixture model").gateway =
            std::sync::Arc::new(Suspended(started.clone()));
        let scope = f.scope.clone();
        let grant = access(f.host(), &scope).expect("grant");
        let (r, tx) = f.review(None).await.expect("review");
        let (result, _) = tokio::time::timeout(Duration::from_secs(3), async {
            tokio::join!(f.confirm(&r, true), async {
                started.notified().await;
                if revoke {
                    grant.request_revoke();
                } else {
                    tx.send_replace(true);
                }
            })
        })
        .await
        .expect("interruption timeout");
        assert_eq!(
            result.expect_err("dispatch interrupted").code,
            "TXT_UNCONFIRMED"
        );
        let state = history(
            &journal(f.host()).expect("journal"),
            &scope_id(&scope),
            &r.path,
            &r.version,
            r.content.clone(),
        )
        .expect("interrupted record");
        assert!(state.turns.is_empty());
        assert_eq!(state.uncertain_request, Some(r.request_id.clone()));
        assert!(f.confirm(&r, true).await.is_err());
        assert!(f.review(None).await.is_err());
    }
}

#[tokio::test]
async fn another_private_root_and_replaced_file_cannot_recover_a_conversation() {
    let mut f = Fixture::new();
    let (r, _tx) = f.review(None).await.expect("first review");
    f.confirm(&r, true).await.expect("confirmed");
    let mut other = Fixture::new();
    assert!(access(other.host(), &f.scope).is_err());
    assert!(
        other
            .review(None)
            .await
            .expect("different profile")
            .0
            .history
            .is_empty()
    );
    assert!(other.review(Some(r.request_id.clone())).await.is_err());
    let path = f.dir.path().join("work/note.txt");
    fs::remove_file(&path).expect("delete");
    assert!(f.review(Some(r.request_id.clone())).await.is_err());
    fs::write(&path, &r.content).expect("restore");
    assert!(
        f.review(None)
            .await
            .expect("clean history")
            .0
            .history
            .is_empty()
    );
    #[cfg(unix)]
    {
        fs::remove_file(&path).expect("remove restored file");
        std::os::unix::fs::symlink(other.dir.path().join("work/note.txt"), &path)
            .expect("outside symlink");
        assert!(f.review(None).await.is_err());
    }
    assert_eq!(f.calls.lock().expect("dispatches").len(), 1);
}
