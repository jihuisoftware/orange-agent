use super::*;
use crate::checkpoints::CheckpointRef;

fn child_config(f: &Fixture, id: &str, steps: u32, calls: u32) -> RunConfig {
    RunConfig {
        run_id: id.into(),
        max_steps: steps,
        max_invocations: calls,
        ..f.config.clone()
    }
}

#[tokio::test]
async fn a_fork_has_fresh_model_and_tool_identity_and_never_inherits_pending_approval() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let initial = j.save_checkpoint("alice", "run-1", "first", None).unwrap();
    let request = || {
        tools(vec![call(
            "reused-model-call",
            "read_file",
            json!({"path":"note.txt"}),
        )])
    };
    let parent_model = ScriptedModel::new(vec![request(), final_response()]);
    let (_cancel, rx) = watch::channel(false);
    let pending = f.advance(&mut j, &parent_model, rx.clone()).await.unwrap();
    let pending_op = pending.pending[0].operation_id.clone();
    let at = j
        .save_checkpoint("alice", "run-1", "waiting", Some("first"))
        .unwrap();
    let child = child_config(&f, "child", 3, 2);
    let mut origin = ForkOrigin {
        schema_version: 1,
        parent_run: "run-1".into(),
        source: CheckpointRef::from(&at),
        expected_head: CheckpointRef::from(&at),
    };
    assert!(matches!(
        j.fork_agent(&child, &origin, "fresh task".into(), &f.grant)
            .await,
        Err(EngineError::RecoveryRequired)
    ));
    f.approve(&j);
    f.advance(&mut j, &parent_model, rx.clone()).await.unwrap();
    let done = f.advance(&mut j, &parent_model, rx.clone()).await.unwrap();
    assert_eq!(done.phase, Phase::Completed);
    let latest = j
        .save_checkpoint("alice", "run-1", "done", Some("waiting"))
        .unwrap();
    assert!(
        j.fork_agent(&child, &origin, "fresh task".into(), &f.grant)
            .await
            .is_err()
    );
    origin.expected_head = CheckpointRef::from(&latest);
    let child_view = j
        .fork_agent(&child, &origin, "fresh task".into(), &f.grant)
        .await
        .unwrap();
    assert_eq!(
        (child_view.phase, child_view.steps, child_view.invocations),
        (Phase::Ready, 0, 0)
    );
    assert!(child_view.pending.is_empty());
    let other_origin = ForkOrigin {
        source: CheckpointRef::from(&initial),
        ..origin.clone()
    };
    assert!(
        j.fork_agent(&child, &other_origin, "fresh task".into(), &f.grant)
            .await
            .is_err()
    );
    assert!(
        j.fork_agent(&child, &origin, "different instruction".into(), &f.grant)
            .await
            .is_err()
    );
    let child_model = ScriptedModel::new(vec![request(), final_response()]);
    let child_pending = j
        .advance_agent("alice", "child", &f.grant, &child_model, rx.clone())
        .await
        .unwrap();
    assert_ne!(child_pending.pending[0].operation_id, pending_op);
    assert!(matches!(
        j.advance_agent("alice", "child", &f.grant, &child_model, rx.clone())
            .await,
        Err(EngineError::ApprovalRequired)
    ));
    {
        let requests = child_model.requests.lock().unwrap();
        assert_eq!(requests[0].messages.len(), 2);
        let wire = serde_json::to_string(&requests[0].messages).unwrap();
        assert!(
            wire.contains("fresh task")
                && !wire.contains("note.txt")
                && !wire.contains("allowed data")
                && !wire.contains(&pending_op)
        );
    }
    drop(j);
    let mut j = f.open();
    let restored = j
        .fork_agent(&child, &origin, "fresh task".into(), &f.grant)
        .await
        .unwrap();
    assert_eq!(
        restored.pending[0].operation_id,
        child_pending.pending[0].operation_id
    );
    assert_eq!(
        j.connection
            .query_row("SELECT count(*) FROM runtime_forks", [], |r| r
                .get::<_, u32>(0))
            .unwrap(),
        1
    );
    j.approve_agent_tool(
        "alice",
        "child",
        &restored.pending[0].operation_id,
        now().unwrap() + 60,
        &f.grant,
    )
    .unwrap();
    j.advance_agent("alice", "child", &f.grant, &child_model, rx.clone())
        .await
        .unwrap();
    assert_eq!(
        j.advance_agent("alice", "child", &f.grant, &child_model, rx)
            .await
            .unwrap()
            .phase,
        Phase::Completed
    );
    std::fs::remove_file(f.workspace.path().join("note.txt")).unwrap();
    assert!(
        j.fork_agent(&child, &origin, "fresh task".into(), &f.grant)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn parent_and_nested_fork_cannot_regenerate_allocated_budgets() {
    let mut f = Fixture::new();
    f.config.max_steps = 4;
    f.config.max_invocations = 2;
    let mut j = f.open();
    f.start(&mut j);
    let cp = j.save_checkpoint("alice", "run-1", "first", None).unwrap();
    let origin = ForkOrigin {
        schema_version: 1,
        parent_run: "run-1".into(),
        source: (&cp).into(),
        expected_head: (&cp).into(),
    };
    let child = child_config(&f, "child", 3, 2);
    let overflow = RunConfig {
        max_output_tokens: child.max_output_tokens + 1,
        ..child.clone()
    };
    assert!(
        j.fork_agent(&overflow, &origin, "task".into(), &f.grant)
            .await
            .is_err()
    );
    j.fork_agent(&child, &origin, "task".into(), &f.grant)
        .await
        .unwrap();
    assert!(
        j.fork_agent(
            &child_config(&f, "sibling", 1, 1),
            &origin,
            "new".into(),
            &f.grant
        )
        .await
        .is_err()
    );
    let cp2 = j.save_checkpoint("alice", "child", "branch", None).unwrap();
    let nested = ForkOrigin {
        schema_version: 1,
        parent_run: "child".into(),
        source: (&cp2).into(),
        expected_head: (&cp2).into(),
    };
    j.fork_agent(
        &child_config(&f, "grandchild", 3, 2),
        &nested,
        "nested".into(),
        &f.grant,
    )
    .await
    .unwrap();
    let model = ScriptedModel::new(vec![final_response()]);
    let (_cancel, rx) = watch::channel(false);
    for id in ["run-1", "child"] {
        assert_eq!(
            j.advance_agent("alice", id, &f.grant, &model, rx.clone())
                .await
                .unwrap()
                .phase,
            Phase::Limited
        );
    }
    assert_eq!(model.calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        j.advance_agent("alice", "grandchild", &f.grant, &model, rx.clone())
            .await
            .unwrap()
            .phase,
        Phase::Completed
    );
    let rows: u32 = j
        .connection
        .query_row("SELECT count(*) FROM runs", [], |r| r.get(0))
        .unwrap();
    assert_eq!(rows, 3);
}

#[tokio::test]
async fn denied_or_interrupted_forks_leave_no_child_and_preserve_the_original_budget() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let cp = j.save_checkpoint("alice", "run-1", "base", None).unwrap();
    let origin = ForkOrigin {
        schema_version: 1,
        parent_run: "run-1".into(),
        source: (&cp).into(),
        expected_head: (&cp).into(),
    };
    let child = child_config(&f, "child", 2, 2);
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../contracts/json-schema/runtime-fork-origin.v1.json"
    ))
    .unwrap();
    let validator = jsonschema::validator_for(&schema).unwrap();
    let mut wire = serde_json::to_value(&origin).unwrap();
    assert!(validator.is_valid(&wire));
    wire["tools"] = serde_json::json!(["write_file"]);
    assert!(!validator.is_valid(&wire));
    assert!(serde_json::from_value::<ForkOrigin>(wire).is_err());
    for invalid in [
        ForkOrigin {
            schema_version: 2,
            ..origin.clone()
        },
        ForkOrigin {
            source: CheckpointRef {
                record_hash: "0".repeat(64),
                ..origin.source.clone()
            },
            ..origin.clone()
        },
    ] {
        assert!(
            j.fork_agent(&child, &invalid, "next".into(), &f.grant)
                .await
                .is_err()
        );
    }
    let foreign = RunConfig {
        owner: "outsider".into(),
        ..child.clone()
    };
    assert!(
        j.fork_agent(&foreign, &origin, "next".into(), &f.grant)
            .await
            .is_err()
    );
    j.connection.execute_batch("CREATE TRIGGER fail_fork BEFORE INSERT ON runtime_forks BEGIN SELECT RAISE(ABORT,'fixture'); END;").unwrap();
    assert!(
        j.fork_agent(&child, &origin, "next".into(), &f.grant)
            .await
            .is_err()
    );
    assert_eq!(
        j.connection
            .query_row("SELECT count(*) FROM runs", [], |r| r.get::<_, u32>(0))
            .unwrap(),
        1
    );
    assert_eq!(
        j.connection
            .query_row(
                "SELECT count(*) FROM events WHERE kind LIKE 'run.fork%'",
                [],
                |r| r.get::<_, u32>(0)
            )
            .unwrap(),
        0
    );
    assert_eq!(
        j.verify_checkpoint_resume("alice", "run-1", "base")
            .unwrap(),
        cp
    );
    j.connection
        .execute_batch("DROP TRIGGER fail_fork")
        .unwrap();
    j.fork_agent(&child, &origin, "next".into(), &f.grant)
        .await
        .unwrap();
    assert!(matches!(
        j.verify_checkpoint_resume("alice", "run-1", "base"),
        Err(crate::checkpoints::CheckpointError::Stale)
    ));
    j.cancel_agent("alice", "run-1", &f.grant).unwrap();
    assert!(
        j.fork_agent(&child, &origin, "next".into(), &f.grant)
            .await
            .is_err()
    );
}

#[tokio::test]
async fn lost_fork_audit_prevents_startup_reconciliation_or_new_dispatch() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let cp = j.save_checkpoint("alice", "run-1", "point", None).unwrap();
    let origin = ForkOrigin {
        schema_version: 1,
        parent_run: "run-1".into(),
        source: (&cp).into(),
        expected_head: (&cp).into(),
    };
    j.fork_agent(
        &child_config(&f, "branch", 2, 1),
        &origin,
        "task".into(),
        &f.grant,
    )
    .await
    .unwrap();
    let path = f.private.path().join("journal.sqlite");
    drop(j);
    let db = rusqlite::Connection::open(&path).unwrap();
    db.execute(
        "DELETE FROM events WHERE kind='run.fork_budget_allocated'",
        [],
    )
    .unwrap();
    let epoch: i64 = db
        .query_row("SELECT epoch FROM runtime_host", [], |r| r.get(0))
        .unwrap();
    drop(db);
    assert!(matches!(
        Journal::open(&path),
        Err(JournalError::UnsupportedVersion)
    ));
    let db = rusqlite::Connection::open(&path).unwrap();
    assert_eq!(
        db.query_row("SELECT epoch FROM runtime_host", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        epoch
    );
}
