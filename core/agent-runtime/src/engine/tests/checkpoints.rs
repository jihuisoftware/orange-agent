use super::*;
use crate::checkpoints::CheckpointError;

#[tokio::test]
async fn same_step_approval_changes_form_distinct_checkpoints_and_never_repeat_a_tool() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let owner = "alice";
    let run = "run-1";
    assert!(
        j.latest_checkpoint(owner, run)
            .expect("no invented history")
            .is_none()
    );
    let first = j
        .save_checkpoint(owner, run, "first", None)
        .expect("initial");
    assert_eq!(
        first,
        j.save_checkpoint(owner, run, "first", None)
            .expect("exact retry")
    );
    assert!(matches!(
        j.latest_checkpoint("another", run),
        Err(CheckpointError::Forbidden)
    ));
    let model = ScriptedModel::new(vec![
        tools(vec![call(
            "call-1",
            "read_file",
            json!({"path":"note.txt"}),
        )]),
        final_response(),
    ]);
    let (_tx, rx) = watch::channel(false);
    let wait = f
        .advance(&mut j, &model, rx.clone())
        .await
        .expect("committed response");
    let op = wait.pending[0].operation_id.clone();
    assert!(matches!(
        j.verify_checkpoint_resume(owner, run, "first"),
        Err(CheckpointError::Stale)
    ));
    let pending = j
        .save_checkpoint(owner, run, "pending", Some("first"))
        .expect("pending checkpoint");
    assert_eq!(pending.snapshot.pending_approvals[0].operation_id, op);
    assert!(!pending.snapshot.pending_approvals[0].approval_recorded);
    j.verify_checkpoint_resume(owner, run, "pending")
        .expect("current data");
    assert!(matches!(
        f.advance(&mut j, &model, rx.clone()).await,
        Err(EngineError::ApprovalRequired)
    ));
    f.approve(&j);
    assert!(matches!(
        j.verify_checkpoint_resume(owner, run, "pending"),
        Err(CheckpointError::Stale)
    ));
    let approved = j
        .save_checkpoint(owner, run, "approved", Some("pending"))
        .expect("same step, new approval");
    assert_eq!(approved.depth, pending.depth + 1);
    assert_eq!(approved.snapshot.steps, pending.snapshot.steps);
    assert_eq!(approved.snapshot.invocations, pending.snapshot.invocations);
    assert!(approved.snapshot.pending_approvals[0].approval_recorded);
    assert_ne!(
        approved.snapshot.pending_approvals[0].binding_hash,
        pending.snapshot.pending_approvals[0].binding_hash
    );
    assert_eq!(
        approved.snapshot.template_hash,
        pending.snapshot.template_hash
    );
    assert!(matches!(
        j.save_checkpoint(owner, run, "branch", Some("first")),
        Err(CheckpointError::Conflict)
    ));
    assert!(matches!(
        j.save_checkpoint(owner, run, "approved", Some("first")),
        Err(CheckpointError::Conflict)
    ));
    drop(j);
    let mut j = f.open();
    assert_eq!(
        j.latest_checkpoint(owner, run).expect("original chain"),
        Some(approved)
    );
    assert!(matches!(
        j.verify_checkpoint_resume(owner, run, "pending"),
        Err(CheckpointError::Conflict)
    ));
    j.verify_checkpoint_resume(owner, run, "approved")
        .expect("original approved head");
    assert_eq!(
        f.advance(&mut j, &model, rx.clone())
            .await
            .expect("one actual read")
            .phase,
        Phase::Ready
    );
    assert!(matches!(
        j.verify_checkpoint_resume(owner, run, "approved"),
        Err(CheckpointError::Stale)
    ));
    assert_eq!(
        f.advance(&mut j, &model, rx.clone())
            .await
            .expect("finish")
            .phase,
        Phase::Completed
    );
    let final_view = j
        .save_checkpoint(owner, run, "finished", Some("approved"))
        .expect("finished");
    assert_eq!(final_view.depth, 4);
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/runtime-checkpoint.v1.json"
    ))
    .expect("checkpoint schema");
    let validator = jsonschema::validator_for(&schema).expect("offline checkpoint contract");
    for checkpoint in [&first, &pending, &final_view] {
        let wire = serde_json::to_value(checkpoint).expect("checkpoint JSON");
        assert!(validator.is_valid(&wire));
    }
    let raw: String = j
        .connection
        .query_row(
            "SELECT group_concat(snapshot) FROM runtime_checkpoints",
            [],
            |r| r.get(0),
        )
        .expect("private checkpoint inventory");
    assert!(
        !raw.contains("note.txt")
            && !raw.contains("allowed data")
            && !raw.contains("Read the authorized content")
    );
    drop(j);
    let mut j = f.open();
    j.verify_checkpoint_resume(owner, run, "finished")
        .expect("terminal");
    assert_eq!(
        f.advance(&mut j, &model, rx)
            .await
            .expect("terminal replay")
            .phase,
        Phase::Completed
    );
    assert_eq!(model.requests.lock().expect("requests").len(), 2);
    assert_eq!(
        j.state(owner, &op).expect("operation").as_deref(),
        Some("succeeded")
    );
    assert_eq!(
        j.save_checkpoint(owner, run, "pending", Some("first"))
            .expect("recover original"),
        pending
    );
    j.revoke_run(owner, run).expect("withdraw run");
    assert!(matches!(
        j.latest_checkpoint(owner, run),
        Err(CheckpointError::Forbidden)
    ));
    assert!(matches!(
        j.save_checkpoint(owner, run, "pending", Some("first")),
        Err(CheckpointError::Forbidden)
    ));
}

#[test]
fn damaged_checkpoint_or_future_format_refuses_open_before_reconciling_dispatch() {
    for change in [
        "PRAGMA ignore_check_constraints=ON; UPDATE runtime_checkpoint_format SET projection=2",
        "UPDATE runtime_checkpoint_heads SET record_hash=printf('%064d',0)",
        "DROP TRIGGER immutable_runtime_checkpoint; UPDATE runtime_checkpoints SET snapshot=json_set(snapshot,'$.projection_version',7)",
        "DROP TRIGGER immutable_runtime_checkpoint; UPDATE runtime_checkpoints SET parent_hash=printf('%064d',0) WHERE depth=2",
    ] {
        let f = Fixture::new();
        let mut j = f.open();
        f.start(&mut j);
        j.save_checkpoint("alice", "run-1", "a", None)
            .expect("before");
        j.connection
            .execute(
                "INSERT INTO events(run_id,kind) VALUES('run-1','fixture.pause')",
                [],
            )
            .expect("distinct event");
        j.save_checkpoint("alice", "run-1", "b", Some("a"))
            .expect("successor");
        j.connection
            .execute_batch(change)
            .expect("controlled corruption");
        j.connection
            .execute(
                "UPDATE runtime_runs SET phase='model_pending' WHERE run_id='run-1'",
                [],
            )
            .expect("unreconciled state");
        let path = j.connection.path().expect("journal path").to_string();
        drop(j);
        assert!(matches!(
            Journal::open(std::path::Path::new(&path)),
            Err(crate::JournalError::UnsupportedVersion)
        ));
        let check =
            rusqlite::Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                .expect("original");
        assert_eq!(
            check
                .query_row("SELECT phase FROM runtime_runs", [], |r| r
                    .get::<_, String>(0))
                .expect("unmodified phase"),
            "model_pending"
        );
    }
}

#[test]
fn a_changed_skill_digest_or_revoked_activation_cannot_resume_its_checkpoint() {
    let f = Fixture::new();
    let mut j = f.open();
    let templates = crate::skills::bundled().expect("bundled");
    let pin = |id: &str| {
        templates
            .iter()
            .find(|t| t.id == id)
            .expect("template")
            .pin()
            .expect("pin")
    };
    let first = pin("orange.text-summary");
    j.set_skill_enabled("alice", &first, 0, true)
        .expect("activation");
    j.start_agent_skill(&f.config, &first, "Summarize this text".into(), &f.grant)
        .expect("bound run");
    let checkpoint = j
        .save_checkpoint("alice", "run-1", "summary", None)
        .expect("bound checkpoint");
    assert_eq!(checkpoint.snapshot.template_hash, first.digest);
    j.set_skill_enabled("alice", &first, 1, false)
        .expect("disable");
    assert!(matches!(
        j.verify_checkpoint_resume("alice", "run-1", "summary"),
        Err(CheckpointError::Forbidden)
    ));
    assert!(matches!(
        j.latest_checkpoint("alice", "run-1"),
        Err(CheckpointError::Forbidden)
    ));
    // A damaged offline copy whose binding points to a different valid template must fail the pre-write check.
    let other = templates
        .iter()
        .find(|t| t.id != first.id)
        .expect("alternative")
        .pin()
        .expect("pin");
    j.set_skill_enabled("alice", &other, 0, true)
        .expect("other activation");
    j.connection
        .execute_batch("DROP TRIGGER immutable_run_skill")
        .expect("fixture");
    j.connection
        .execute(
            "UPDATE runtime_skill_bindings SET digest=? WHERE run_id='run-1'",
            [other.digest],
        )
        .expect("alternate valid digest");
    let path = j.connection.path().expect("path").to_string();
    drop(j);
    assert!(matches!(
        Journal::open(std::path::Path::new(&path)),
        Err(crate::JournalError::UnsupportedVersion)
    ));
}

#[test]
fn unresolved_model_and_tool_work_requires_separate_reconciliation() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    j.connection
        .execute(
            "UPDATE runtime_runs SET phase='model_pending' WHERE run_id='run-1'",
            [],
        )
        .expect("unsettled dispatch");
    j.save_checkpoint("alice", "run-1", "waiting", None)
        .expect("capture metadata");
    assert!(matches!(
        j.verify_checkpoint_resume("alice", "run-1", "waiting"),
        Err(CheckpointError::Unresolved)
    ));
    assert_eq!(
        j.connection
            .query_row("SELECT count(*) FROM operations", [], |r| r
                .get::<_, i64>(0))
            .expect("no dispatch"),
        0
    );
}
