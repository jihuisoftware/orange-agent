use super::*;
use crate::engine::{GatewayFailure, ModelFuture, ModelGateway, Phase, RunConfig};
use orange_protocol::{
    local_model::LocalModelIdentity,
    model::{GenerateRequest, Message, ResponseCandidate, Role},
};
use std::sync::atomic::{AtomicUsize, Ordering};
use tokio::sync::watch;

fn model() -> LocalModelIdentity {
    LocalModelIdentity {
        alias: "local-summary".into(),
        context_tokens: 4096,
        model_sha256: "a".repeat(64),
        executable_sha256: "b".repeat(64),
    }
}
struct Peer {
    calls: AtomicUsize,
    hang: bool,
    entered: tokio::sync::Notify,
}
impl Peer {
    fn new(hang: bool) -> Self {
        Self {
            calls: AtomicUsize::new(0),
            hang,
            entered: tokio::sync::Notify::new(),
        }
    }
}
impl ModelGateway for Peer {
    fn generate<'a>(
        &'a self,
        req: &'a GenerateRequest,
        _cancel: watch::Receiver<bool>,
    ) -> ModelFuture<'a> {
        Box::pin(async move {
            assert!(req.tools.is_empty());
            assert_eq!(req.model_version, "local-summary");
            self.calls.fetch_add(1, Ordering::SeqCst);
            self.entered.notify_one();
            if self.hang {
                std::future::pending::<()>().await;
            }
            Ok::<_, GatewayFailure>(ResponseCandidate {
                response_id: "summary-response".into(),
                text: "Local summary".into(),
                tool_calls: vec![],
                native_usage: None,
                finish_reason: "stop".into(),
            })
        })
    }
}
fn uid() -> String {
    uuid::Uuid::new_v4().to_string()
}
fn activate(f: &mut Fixture, request: &str) -> ActivationReceipt {
    f.journal
        .activate_local_summary(
            "alice",
            &f.request.schedule_id,
            &f.request.grant_id,
            request,
            &f.access,
            &model(),
        )
        .expect("fixture: activate local summary")
}
fn tick(f: &mut Fixture, id: &str) -> Result<ScheduleTick, EngineError> {
    f.journal.tick_local_summary(
        "alice",
        &f.request.schedule_id,
        &f.request.grant_id,
        id,
        &f.access,
        &model(),
    )
}
fn due(f: &mut Fixture) {
    let slot = f
        .journal
        .consent_forecast(
            "alice",
            &f.request.schedule_id,
            &f.request.grant_id,
            &f.access,
            "local-summary",
            1,
        )
        .expect("fixture: consent forecast")
        .upcoming
        .remove(0);
    let t = slot
        .slot
        .scheduled_utc
        .parse::<jiff::Timestamp>()
        .expect("fixture: parse")
        .as_second();
    f.journal
        .connection
        .execute("UPDATE local_schedule_clock SET seen=?", [t])
        .expect("fixture: execute");
}
#[tokio::test]
async fn one_due_slot_runs_one_tool_free_summary_on_the_exact_activated_connection() {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    let activation = uid();
    assert!(tick(&mut f, &activation).is_err());
    let a = activate(&mut f, &activation);
    assert_eq!(activate(&mut f, &activation), a);
    assert!(
        f.journal
            .activate_local_summary(
                "alice",
                &f.request.schedule_id,
                &f.request.grant_id,
                &uid(),
                &f.access,
                &model()
            )
            .is_err()
    );
    assert!(
        tick(&mut f, &activation)
            .expect("fixture: tick")
            .occurrence
            .is_none()
    );
    due(&mut f);
    let result = tick(&mut f, &activation).expect("fixture: tick");
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/local-schedule-execution.v1.json"
    ))
    .expect("fixture: from str");
    for (name, body) in [
        (
            "ActivationReceipt",
            serde_json::to_value(&a).expect("fixture: to value"),
        ),
        (
            "ScheduleTick",
            serde_json::to_value(&result).expect("fixture: to value"),
        ),
    ] {
        let mut s = schema.clone();
        s["$ref"] = format!("#/$defs/{name}").into();
        let validator = jsonschema::validator_for(&s).expect("fixture: validator for");
        assert!(validator.is_valid(&body));
        let mut illegal = body;
        illegal["approve_tools"] = true.into();
        assert!(!validator.is_valid(&illegal));
    }
    let run = result.runnable_run_id.expect(
        "fixture: one due slot runs one tool free summary on the exact activated connection",
    );
    assert_eq!(
        result
            .occurrence
            .as_ref()
            .expect("fixture: as ref")
            .run_id
            .as_deref(),
        Some(run.as_str())
    );
    assert_eq!(
        f.journal
            .latest_local_occurrence("alice", &f.request.schedule_id, &activation)
            .expect("fixture: latest local occurrence"),
        result.occurrence
    );
    assert!(
        f.journal
            .latest_local_occurrence("outsider", &f.request.schedule_id, &activation)
            .is_err()
    );
    let retry = tick(&mut f, &activation).expect("fixture: tick");
    assert!(retry.occurrence.is_none());
    assert_eq!(retry.runnable_run_id.as_deref(), Some(run.as_str()));
    let peer = Peer::new(false);
    let (_stop, rx) = watch::channel(false);
    assert!(
        f.journal
            .advance_agent("alice", &run, &f.access, &peer, rx.clone())
            .await
            .is_err()
    );
    let mut other = model();
    other.model_sha256 = "c".repeat(64);
    assert!(
        f.journal
            .advance_local_summary(
                "alice",
                ActivatedRun {
                    activation_id: &activation,
                    run_id: &run
                },
                &f.access,
                &other,
                &peer,
                rx.clone()
            )
            .await
            .is_err()
    );
    assert_eq!(peer.calls.load(Ordering::SeqCst), 0);
    let done = f
        .journal
        .advance_local_summary(
            "alice",
            ActivatedRun {
                activation_id: &activation,
                run_id: &run,
            },
            &f.access,
            &model(),
            &peer,
            rx.clone(),
        )
        .await
        .expect(
            "fixture: one due slot runs one tool free summary on the exact activated connection",
        );
    assert_eq!(done.phase, Phase::Completed);
    assert_eq!(done.final_text.as_deref(), Some("Local summary"));
    assert!(
        tick(&mut f, &activation)
            .expect("fixture: tick")
            .runnable_run_id
            .is_none()
    );
    assert_eq!(peer.calls.load(Ordering::SeqCst), 1);
    assert_eq!(f.journal.connection.query_row("SELECT (SELECT count(*) FROM local_schedule_occurrences),(SELECT count(*) FROM operations)",[],|r|Ok((r.get::<_,u32>(0)?,r.get::<_,u32>(1)?))).expect("fixture: query row"),(1,0));
}
#[tokio::test]
async fn dropped_model_and_withdrawal_preserve_the_original_unknown_and_never_reissue_it() {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    let a = activate(&mut f, &uid());
    due(&mut f);
    let run = tick(&mut f, &a.activation_id)
        .expect("fixture: tick")
        .runnable_run_id
        .expect("fixture: dropped model and withdrawal preserve the original unknown and never reissue it");
    let peer = Peer::new(true);
    let (_stop, rx) = watch::channel(false);
    let identity = model();
    let mut pending = Box::pin(f.journal.advance_local_summary(
        "alice",
        ActivatedRun {
            activation_id: &a.activation_id,
            run_id: &run,
        },
        &f.access,
        &identity,
        &peer,
        rx.clone(),
    ));
    tokio::select! {_=peer.entered.notified()=>{},res=&mut pending=>panic!("unexpected model completion {res:?}")};
    drop(pending);
    assert!(
        tick(&mut f, &a.activation_id)
            .expect("fixture: tick")
            .reconciliation_required
    );
    f.journal
        .withdraw_schedule_consent("alice", &f.request.schedule_id, &a.grant_id)
        .expect("fixture: withdraw schedule consent");
    let path = f._state.path().join("journal.sqlite");
    drop(f.journal);
    f.journal = Journal::open(&path).expect("fixture: open");
    assert!(tick(&mut f, &a.activation_id).is_err());
    assert_eq!(
        f.journal
            .connection
            .query_row(
                "SELECT state FROM runtime_invocations WHERE run_id=?",
                [&run],
                |r| r.get::<_, String>(0)
            )
            .expect("fixture: query row"),
        "unknown"
    );
    assert_eq!(
        f.journal
            .connection
            .query_row("SELECT count(*) FROM local_schedule_in_flight", [], |r| r
                .get::<_, u32>(
                0
            ))
            .expect("fixture: query row"),
        1
    );
    assert_eq!(peer.calls.load(Ordering::SeqCst), 1);
    assert_eq!(f.inputs(), 0);
}
#[test]
fn failed_atomic_link_leaves_no_run_and_manual_priority_has_a_durable_skip() {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    let a = activate(&mut f, &uid());
    due(&mut f);
    f.journal.connection.execute_batch("CREATE TRIGGER abort_one_occurrence BEFORE INSERT ON local_schedule_occurrences BEGIN SELECT RAISE(ABORT,'injected'); END;").expect("fixture: execute batch");
    assert!(tick(&mut f, &a.activation_id).is_err());
    let n: u32 = f
        .journal
        .connection
        .query_row("SELECT count(*) FROM runs", [], |r| r.get(0))
        .expect("fixture: query row");
    assert_eq!(n, 0);
    f.journal
        .connection
        .execute_batch("DROP TRIGGER abort_one_occurrence")
        .expect("fixture: execute batch");
    let now = f
        .journal
        .observe_schedule_time()
        .expect("fixture: observe schedule time");
    let c = RunConfig {
        owner: "alice".into(),
        run_id: "manual".into(),
        policy: f.access.policy().into(),
        environment: f.access.environment().into(),
        model_version: "local-summary".into(),
        max_steps: 2,
        max_invocations: 2,
        max_output_tokens: 64,
        deadline_unix: now + 600,
    };
    f.journal
        .start_agent(
            &c,
            vec![Message::plain(Role::User, "manual request".into())],
            &f.access,
        )
        .expect("fixture: start agent");
    let first = tick(&mut f, &a.activation_id).expect("fixture: tick");
    assert_eq!(
        first
            .occurrence
            .expect(
                "fixture: failed atomic link leaves no run and manual priority has a durable skip"
            )
            .skip_reason
            .as_deref(),
        Some("manual_priority")
    );
    assert!(first.runnable_run_id.is_none());
    f.journal
        .cancel_agent_run("alice", "manual")
        .expect("fixture: cancel agent run");
    assert!(
        tick(&mut f, &a.activation_id)
            .expect("fixture: tick")
            .occurrence
            .is_none()
    );
    due(&mut f);
    let next = tick(&mut f, &a.activation_id).expect("fixture: tick");
    assert!(next.runnable_run_id.is_some());
    assert_eq!(
        f.journal
            .connection
            .query_row("SELECT count(*) FROM local_schedule_occurrences", [], |r| r
                .get::<_, u32>(0))
            .expect("fixture: query row"),
        2
    );
}

#[test]
fn a_second_activation_skips_overlap_and_deadline_never_renews_an_idle_run() {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    let a = activate(&mut f, &uid());
    let original_schedule = f.request.schedule_id.clone();
    let original_grant = f.request.grant_id.clone();
    f.request.schedule_id = uid();
    f.request.grant_id = uid();
    f.grant().expect("fixture: grant");
    let b = activate(&mut f, &uid());
    due(&mut f);
    let current = f
        .journal
        .tick_local_summary(
            "alice",
            &original_schedule,
            &original_grant,
            &a.activation_id,
            &f.access,
            &model(),
        )
        .expect("fixture: tick local summary");
    let run = current
        .runnable_run_id
        .expect("fixture: a second activation skips overlap and deadline never renews an idle run");
    let blocked = tick(&mut f, &b.activation_id).expect("fixture: tick");
    assert_eq!(
        blocked
            .occurrence
            .expect(
                "fixture: a second activation skips overlap and deadline never renews an idle run"
            )
            .skip_reason
            .as_deref(),
        Some("auto_in_flight")
    );
    assert!(blocked.runnable_run_id.is_none());
    let deadline = f
        .journal
        .agent_config("alice", &run)
        .expect("fixture: agent config")
        .deadline_unix;
    f.journal
        .connection
        .execute("UPDATE local_schedule_clock SET seen=?", [deadline])
        .expect("fixture: execute");
    let observed = tick(&mut f, &b.activation_id).expect("fixture: tick");
    assert!(observed.runnable_run_id.is_none());
    assert_eq!(
        f.journal
            .agent_view("alice", &run)
            .expect("fixture: agent view")
            .phase,
        Phase::Limited
    );
    assert_eq!(
        f.journal
            .connection
            .query_row(
                "SELECT count(*) FROM events WHERE kind='run.schedule_deadline'",
                [],
                |r| r.get::<_, u32>(0)
            )
            .expect("fixture: query row"),
        1
    );
    assert_eq!(
        f.journal
            .connection
            .query_row("SELECT count(*) FROM runtime_invocations", [], |r| r
                .get::<_, u32>(0))
            .expect("fixture: query row"),
        0
    );
}

#[tokio::test]
async fn expired_manual_intent_does_not_starve_another_slot_and_terminal_reads_still_check_activation()
 {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    let a = activate(&mut f, &uid());
    let real = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .expect("fixture: duration since")
        .as_secs() as i64;
    let c = RunConfig {
        owner: "alice".into(),
        run_id: "old-manual".into(),
        policy: f.access.policy().into(),
        environment: f.access.environment().into(),
        model_version: "local-summary".into(),
        max_steps: 2,
        max_invocations: 2,
        max_output_tokens: 64,
        deadline_unix: real + 60,
    };
    f.journal
        .start_agent(
            &c,
            vec![Message::plain(Role::User, "old manual".into())],
            &f.access,
        )
        .expect("fixture: start agent");
    due(&mut f);
    f.journal
        .connection
        .execute(
            "UPDATE local_schedule_clock SET seen=max(seen, ?)",
            [c.deadline_unix],
        )
        .expect("fixture: execute");
    let linked = tick(&mut f, &a.activation_id).expect("fixture: tick");
    let run = linked.runnable_run_id.expect("fixture: expired manual intent does not starve another slot and terminal reads still check activation");
    let peer = Peer::new(false);
    let (_tx, rx) = watch::channel(false);
    let completed = f
        .journal
        .advance_local_summary(
            "alice",
            ActivatedRun {
                activation_id: &a.activation_id,
                run_id: &run,
            },
            &f.access,
            &model(),
            &peer,
            rx.clone(),
        )
        .await
        .expect("fixture: expired manual intent does not starve another slot and terminal reads still check activation");
    assert_eq!(completed.phase, Phase::Completed);
    assert!(
        f.journal
            .advance_local_summary(
                "alice",
                ActivatedRun {
                    activation_id: "other",
                    run_id: &run
                },
                &f.access,
                &model(),
                &peer,
                rx.clone()
            )
            .await
            .is_err()
    );
    f.journal
        .withdraw_schedule_consent("alice", &f.request.schedule_id, &a.grant_id)
        .expect("fixture: withdraw schedule consent");
    assert!(
        f.journal
            .advance_local_summary(
                "alice",
                ActivatedRun {
                    activation_id: &a.activation_id,
                    run_id: &run
                },
                &f.access,
                &model(),
                &peer,
                rx
            )
            .await
            .is_err()
    );
    assert_eq!(peer.calls.load(Ordering::SeqCst), 1);
}

#[test]
fn latest_receipt_is_read_only_and_corrupted_occurrence_identity_fails_before_recovery() {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    let a = activate(&mut f, &uid());
    due(&mut f);
    let original = tick(&mut f, &a.activation_id).expect("fixture: tick").occurrence.expect("fixture: latest receipt is read only and corrupted occurrence identity fails before recovery");
    let path = f._state.path().join("journal.sqlite");
    drop(f.journal);
    let read = crate::checkpoints::CheckpointReader::open(&path).expect("fixture: open");
    assert_eq!(
        read.latest_local_occurrence("alice", &a.schedule_id, &a.activation_id)
            .expect("fixture: latest local occurrence"),
        Some(original)
    );
    drop(read);
    let db = Connection::open(&path).expect("fixture: open");
    let epoch: i64 = db
        .query_row("SELECT epoch FROM runtime_host", [], |r| r.get(0))
        .expect("fixture: query row");
    let trigger: String = db
        .query_row(
            "SELECT sql FROM sqlite_schema WHERE name='immutable_local_occurrence'",
            [],
            |r| r.get(0),
        )
        .expect("fixture: query row");
    db.execute_batch("DROP TRIGGER immutable_local_occurrence; UPDATE local_schedule_occurrences SET scheduled_utc='2030-01-01T00:00:00Z'").expect("fixture: execute batch");
    db.execute_batch(&trigger).expect("fixture: execute batch");
    drop(db);
    assert!(matches!(
        Journal::open(&path),
        Err(JournalError::UnsupportedVersion)
    ));
    let db = Connection::open(&path).expect("fixture: open");
    assert_eq!(
        db.query_row("SELECT epoch FROM runtime_host", [], |r| r.get::<_, i64>(0))
            .expect("fixture: query row"),
        epoch
    );
}

#[test]
fn inventory_recovers_activation_without_reading_prompts_or_changing_host_epoch() {
    let mut f = Fixture::new();
    f.grant().expect("fixture: grant");
    let initial = f
        .journal
        .local_schedule_inventory("alice", &f.request.workspace_id, &f.access)
        .expect("fixture: local schedule inventory");
    assert_eq!(initial.len(), 1);
    assert!(initial[0].activation_id.is_none());
    assert_eq!(initial[0].grant_id, f.request.grant_id);
    assert!(
        f.journal
            .local_schedule_inventory("bob", &f.request.workspace_id, &f.access)
            .is_err()
    );
    let other = tempfile::tempdir().expect("fixture: tempdir");
    let w = f
        .journal
        .authorize_workspace("alice", "other", other.path(), "read-policy")
        .expect("fixture: authorize workspace");
    assert!(
        f.journal
            .local_schedule_inventory("alice", &w.workspace_id, &f.access)
            .is_err()
    );
    let own = f
        .journal
        .open_workspace("alice", &w.workspace_id)
        .expect("fixture: open workspace");
    assert!(
        f.journal
            .local_schedule_inventory("alice", &w.workspace_id, &own)
            .expect("fixture: local schedule inventory")
            .is_empty()
    );
    let receipt = activate(&mut f, &uid());
    let path = f._state.path().join("journal.sqlite");
    let epoch = f
        .journal
        .connection
        .query_row("SELECT epoch FROM runtime_host", [], |r| r.get::<_, i64>(0))
        .expect("fixture: query row");
    drop(f.journal);
    let reader = crate::checkpoints::CheckpointReader::open(&path).expect("fixture: open");
    assert!(
        reader
            .local_schedule_inventory("alice", &f.request.workspace_id, &f.access)
            .is_err()
    );
    let reopened = WorkspaceGrant::open(
        "alice",
        &f.request.workspace_id,
        "read-policy",
        f._workspace.path(),
        &[f._state.path().to_path_buf()],
    )
    .expect("fresh OS workspace access");
    let restored = reader
        .local_schedule_inventory("alice", &f.request.workspace_id, &reopened)
        .expect("fixture: local schedule inventory");
    assert_eq!(
        restored[0].activation_id.as_deref(),
        Some(receipt.activation_id.as_str())
    );
    let wire = serde_json::to_value(restored).expect("fixture: to value");
    let mut schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/local-schedule-execution.v1.json"
    ))
    .expect("inventory schema");
    schema["$ref"] = "#/$defs/LocalScheduleInventory".into();
    let validator = jsonschema::validator_for(&schema).expect("inventory validation");
    assert!(validator.is_valid(&wire));
    let mut invalid = wire.clone();
    invalid[0]["instruction"] = "private".into();
    assert!(!validator.is_valid(&invalid));
    assert!(!wire.to_string().contains("private local task"));
    assert!(wire[0].get("instruction").is_none());
    drop(reader);
    let db = Connection::open(&path).expect("fixture: open");
    assert_eq!(db.query_row("SELECT epoch,(SELECT count(*) FROM runs),(SELECT count(*) FROM local_schedule_occurrences) FROM runtime_host",[],|r|Ok((r.get::<_,i64>(0)?,r.get::<_,u32>(1)?,r.get::<_,u32>(2)?))).expect("fixture: query row"),(epoch,0,0));
    drop(db);
    let mut journal = Journal::open(&path).expect("fixture: open");
    journal
        .withdraw_schedule_consent("alice", &receipt.schedule_id, &receipt.grant_id)
        .expect("fixture: withdraw schedule consent");
    assert!(
        journal
            .local_schedule_inventory("alice", &f.request.workspace_id, &reopened)
            .expect("fixture: local schedule inventory")
            .is_empty()
    );
}
