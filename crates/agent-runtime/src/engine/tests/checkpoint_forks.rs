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

#[tokio::test]
async fn cancelling_the_parent_fences_an_already_created_child_across_reopen() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let saved = j
        .save_checkpoint("alice", "run-1", "initial", None)
        .unwrap();
    let origin = ForkOrigin {
        schema_version: 1,
        parent_run: "run-1".into(),
        source: (&saved).into(),
        expected_head: (&saved).into(),
    };
    let config = child_config(&f, "child", 4, 3);
    j.fork_agent(
        &config,
        &origin,
        "new independent instruction".into(),
        &f.grant,
    )
    .await
    .unwrap();
    j.cancel_agent_run("alice", "run-1").unwrap();
    drop(j);
    let mut j = f.open();
    let model = ScriptedModel::new(vec![final_response()]);
    let (_tx, rx) = watch::channel(false);
    let _ = j
        .advance_agent("alice", "child", &f.grant, &model, rx)
        .await;
    assert_eq!(
        model.calls.load(Ordering::SeqCst),
        0,
        "cancelled parent must prevent new child dispatch"
    );
}

fn family_origin(j: &mut Journal, parent: &str, checkpoint: &str) -> ForkOrigin {
    let cp = j
        .save_checkpoint("alice", parent, checkpoint, None)
        .unwrap();
    ForkOrigin {
        schema_version: 1,
        parent_run: parent.into(),
        source: (&cp).into(),
        expected_head: (&cp).into(),
    }
}

#[tokio::test]
async fn four_occupied_slots_eight_lifetime_children_and_depth_two_apply_to_the_whole_tree() {
    let mut f = Fixture::new();
    f.config.max_invocations = 30;
    let mut j = f.open();
    f.start(&mut j);
    let root = family_origin(&mut j, "run-1", "root-point");
    let branch = child_config(&f, "branch", 8, 6);
    j.fork_agent(&branch, &root, "branch".into(), &f.grant)
        .await
        .unwrap();
    let mid = family_origin(&mut j, "branch", "branch-point");
    let leaf = child_config(&f, "leaf", 2, 2);
    j.fork_agent(&leaf, &mid, "leaf".into(), &f.grant)
        .await
        .unwrap();
    let tip = family_origin(&mut j, "leaf", "leaf-point");
    assert!(matches!(
        j.fork_agent(
            &child_config(&f, "too-deep", 1, 1),
            &tip,
            "x".into(),
            &f.grant
        )
        .await,
        Err(EngineError::ForkLimit(ForkLimit::Depth))
    ));
    for id in ["one", "two"] {
        j.fork_agent(
            &child_config(&f, id, 1, 1),
            &root,
            "root child".into(),
            &f.grant,
        )
        .await
        .unwrap();
    }
    let view = j.fork_family("alice", "leaf").unwrap();
    assert_eq!(
        (
            view.root_run.as_str(),
            view.depth,
            view.children,
            view.occupied
        ),
        ("run-1", 2, 4, 4)
    );
    assert_eq!((view.remaining_steps, view.remaining_invocations), (2, 2));
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../contracts/json-schema/runtime-fork-family.v1.json"
    ))
    .unwrap();
    assert!(
        jsonschema::validator_for(&schema)
            .unwrap()
            .is_valid(&serde_json::to_value(&view).unwrap())
    );
    assert!(j.fork_family("intruder", "leaf").is_err());
    assert!(matches!(
        j.fork_agent(&child_config(&f, "fifth", 1, 1), &mid, "x".into(), &f.grant)
            .await,
        Err(EngineError::ForkLimit(ForkLimit::Concurrent))
    ));
    assert_eq!(
        j.fork_agent(&leaf, &mid, "leaf".into(), &f.grant)
            .await
            .unwrap()
            .run_id,
        "leaf"
    );
    j.cancel_agent_run("alice", "branch").unwrap();
    assert!(j.fork_family("alice", "leaf").is_err());
    assert_eq!(j.fork_family("alice", "one").unwrap().occupied, 2);
    for id in ["three", "four", "five", "six"] {
        j.fork_agent(
            &child_config(&f, id, 1, 1),
            &mid,
            "invalid parent".into(),
            &f.grant,
        )
        .await
        .unwrap_err();
        j.fork_agent(
            &child_config(&f, id, 1, 1),
            &root,
            "root child".into(),
            &f.grant,
        )
        .await
        .unwrap();
        j.cancel_agent_run("alice", id).unwrap();
    }
    assert_eq!(j.fork_family("alice", "run-1").unwrap().children, 8);
    assert!(matches!(
        j.fork_agent(
            &child_config(&f, "ninth", 1, 1),
            &root,
            "x".into(),
            &f.grant
        )
        .await,
        Err(EngineError::ForkLimit(ForkLimit::Lifetime))
    ));
    assert_eq!(
        j.connection
            .query_row("SELECT count(*) FROM runs", [], |r| r.get::<_, i64>(0))
            .unwrap(),
        9
    );
}

#[tokio::test]
async fn interrupted_child_after_cancellation_retains_its_slot_and_cannot_submit_or_replay() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let origin = family_origin(&mut j, "run-1", "point");
    for id in ["a", "b", "c", "d"] {
        j.fork_agent(
            &child_config(&f, id, 2, 2),
            &origin,
            "child".into(),
            &f.grant,
        )
        .await
        .unwrap();
    }
    j.connection.execute("INSERT INTO runtime_invocations(invocation,run_id,ordinal,request,request_digest,state,epoch,fencing,attempt)
        SELECT 'late','a',1,'{}',?1,'dispatched',epoch,1,1 FROM runtime_host",[&origin.source.record_hash]).unwrap();
    j.cancel_agent_run("alice", "a").unwrap();
    assert_eq!(j.fork_family("alice", "run-1").unwrap().occupied, 4);
    assert!(matches!(
        j.fork_agent(
            &child_config(&f, "other", 2, 2),
            &origin,
            "other".into(),
            &f.grant
        )
        .await,
        Err(EngineError::ForkLimit(ForkLimit::Concurrent))
    ));
    j.revoke_run("alice", "run-1").unwrap();
    drop(j);
    let mut j = f.open();
    let model = ScriptedModel::new(vec![final_response()]);
    let (_tx, rx) = watch::channel(false);
    for id in ["a", "b", "c", "d"] {
        let _ = j
            .advance_agent("alice", id, &f.grant, &model, rx.clone())
            .await;
    }
    assert_eq!(model.calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        j.connection
            .query_row(
                "SELECT state FROM runtime_invocations WHERE invocation='late'",
                [],
                |r| r.get::<_, String>(0)
            )
            .unwrap(),
        "unknown"
    );
    assert_eq!(
        j.connection
            .query_row("SELECT count(*) FROM runtime_fork_fences", [], |r| r
                .get::<_, i64>(0))
            .unwrap(),
        4
    );
    assert_eq!(
        j.connection
            .query_row(
                "SELECT count(*) FROM events WHERE kind='run.fork_fenced'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .unwrap(),
        4
    );
}

#[tokio::test]
async fn damaged_family_position_refuses_startup_without_changing_interrupted_work() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let origin = family_origin(&mut j, "run-1", "point");
    j.fork_agent(
        &child_config(&f, "branch", 2, 2),
        &origin,
        "x".into(),
        &f.grant,
    )
    .await
    .unwrap();
    let path = f.private.path().join("journal.sqlite");
    drop(j);
    let db = rusqlite::Connection::open(&path).unwrap();
    let epoch: i64 = db
        .query_row("SELECT epoch FROM runtime_host", [], |r| r.get(0))
        .unwrap();
    let trigger: String = db
        .query_row(
            "SELECT sql FROM sqlite_schema WHERE name='immutable_fork_position'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    db.execute_batch(
        "DROP TRIGGER immutable_fork_position; UPDATE runtime_fork_positions SET depth=2",
    )
    .unwrap();
    db.execute_batch(&trigger).unwrap();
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

#[tokio::test]
async fn stale_child_retries_preserve_the_shared_read_grant_and_the_sibling_can_still_run() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let root = family_origin(&mut j, "run-1", "base");
    for run in ["branch", "sibling"] {
        j.fork_agent(
            &child_config(&f, run, 4, 3),
            &root,
            "new task".into(),
            &f.grant,
        )
        .await
        .unwrap();
    }
    let branch = family_origin(&mut j, "branch", "branch-base");
    j.fork_agent(
        &child_config(&f, "leaf", 1, 1),
        &branch,
        "child".into(),
        &f.grant,
    )
    .await
    .unwrap();
    j.cancel_agent_run("alice", "branch").unwrap();
    let watermark: i64 = j
        .connection
        .query_row("SELECT max(seq) FROM events WHERE run_id='leaf'", [], |r| {
            r.get(0)
        })
        .unwrap();
    let model = ScriptedModel::new(vec![final_response()]);
    let (_tx, rx) = watch::channel(false);
    for _ in 0..2 {
        assert_eq!(
            j.advance_agent("alice", "leaf", &f.grant, &model, rx.clone())
                .await
                .unwrap()
                .phase,
            Phase::Cancelled
        );
        j.cancel_agent_run("alice", "leaf").unwrap();
        j.cancel_agent("alice", "leaf", &f.grant).unwrap();
    }
    assert!(
        !f.grant.is_revoked(),
        "a fenced leaf must not revoke a live sibling's read grant"
    );
    let after: i64 = j
        .connection
        .query_row("SELECT max(seq) FROM events WHERE run_id='leaf'", [], |r| {
            r.get(0)
        })
        .unwrap();
    assert_eq!(
        watermark, after,
        "a stale retry cannot append another cancellation receipt"
    );
    assert_eq!(
        j.advance_agent("alice", "sibling", &f.grant, &model, rx)
            .await
            .unwrap()
            .phase,
        Phase::Completed
    );
    assert_eq!(model.calls.load(Ordering::SeqCst), 1);
}

#[test]
fn direct_cancel_retry_after_reopen_keeps_one_receipt_and_checks_owner() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    j.cancel_agent_run("alice", "run-1").unwrap();
    drop(j);
    let mut j = f.open();
    assert!(j.cancel_agent_run("outsider", "run-1").is_err());
    assert_eq!(
        j.cancel_agent("alice", "run-1", &f.grant).unwrap().phase,
        Phase::Cancelled
    );
    assert!(!f.grant.is_revoked());
    assert_eq!(
        j.connection
            .query_row(
                "SELECT count(*) FROM events WHERE run_id='run-1' AND kind='run.cancelled'",
                [],
                |r| r.get::<_, u32>(0)
            )
            .unwrap(),
        1
    );
}
