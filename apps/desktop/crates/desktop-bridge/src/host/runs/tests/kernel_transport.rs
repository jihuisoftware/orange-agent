//! Real desktop actor, SQLite and file tools. The deterministic gateway is test-only.
use super::*;
use serde_json::{Value, json};

async fn wire(handle: &str, scope: Option<&api::HostWorkspaceRef>, command: Value) -> Value {
    let payload = json!({"schema_version":1,"command":command}).to_string();
    let raw = api::host_request_v1(handle.to_owned(), scope.cloned(), payload)
        .await
        .expect("desktop transport");
    let reply: Value = serde_json::from_str(&raw).expect("typed JSON reply");
    assert_eq!(reply["schema_version"], 1);
    reply["result"].clone()
}

pub(super) async fn exercise(handle: &str, parent: &Path) {
    let path = parent.join("kernel-workspace");
    fs::create_dir(&path).expect("new workspace");
    fs::write(path.join("note.txt"), "actual fixture data").expect("authorized content");
    fs::write(path.join("quote.txt"), "fixture final\n").expect("quotation source");
    let workspace = api::authorize_workspace(
        handle.into(),
        "kernel-workspace".into(),
        path.display().to_string(),
    )
    .await
    .expect("OS grant");
    let scope = api::HostWorkspaceRef {
        workspace_id: workspace.workspace_id,
        permission_version: workspace.permission_version,
        session_token: workspace.session_token.expect("live session"),
    };
    let stale = api::HostWorkspaceRef {
        session_token: "expired".into(),
        ..scope.clone()
    };
    let target = json!({"thread_id":"thread:alpha","run_id":"kernel-read"});
    let foreign = json!({"thread_id":"thread:beta","run_id":"kernel-read"});
    let model = install(handle, false).await;
    for name in ["thread:alpha", "thread:beta"] {
        assert_eq!(
            wire(
                handle,
                None,
                json!({"type":"create_thread","thread_id":name})
            )
            .await,
            json!({"type":"thread_created","thread_id":name})
        );
    }
    let start = json!({"type":"start_run","target":target,"instruction":"Read note.txt"});
    assert_eq!(
        wire(handle, Some(&stale), start.clone()).await["code"],
        "forbidden"
    );
    let accepted = wire(handle, Some(&scope), start.clone()).await;
    assert_eq!(accepted["phase"], "ready");
    assert_eq!(accepted, wire(handle, Some(&scope), start).await);
    let locate = json!({"type":"locate_run","run_id":"kernel-read"});
    assert_eq!(wire(handle, Some(&scope), locate.clone()).await, accepted);
    assert_eq!(
        wire(handle, Some(&stale), locate).await["code"],
        "forbidden"
    );
    let run = api::inspect_run(handle.into(), "kernel-read".into())
        .await
        .expect("authorized run");
    let pending = step(handle, &run).await.expect("model proposes read");
    let op = &pending.pending[0].operation_id;
    let review = wire(
        handle,
        Some(&scope),
        json!({"type":"review_tool","target":target,"operation_id":op}),
    )
    .await;
    assert_eq!(review["arguments"]["path"], "note.txt");
    assert_eq!(
        wire(
            handle,
            Some(&scope),
            json!({"type":"review_tool","target":foreign,"operation_id":op})
        )
        .await["code"],
        "forbidden"
    );
    let clipped = json!({"type":"select_tool_view","target":target,"change_id":"one","expected_revision":"0","tools":[]});
    assert_eq!(
        wire(handle, Some(&scope), clipped.clone()).await["view"]["revision"],
        "1"
    );
    assert_eq!(
        wire(handle, Some(&scope), clipped).await["view"]["tools"],
        json!([])
    );
    let pause = json!({"type":"pause_run","target":target,"pause_id":"review"});
    assert_eq!(
        wire(handle, Some(&scope), pause.clone()).await["receipt"]["state"],
        "paused"
    );
    assert_eq!(
        wire(
            handle,
            Some(&scope),
            json!({"type":"active_pause","target":target})
        )
        .await["receipt"]["pause_id"],
        "review"
    );
    assert_eq!(
        api::inspect_run(handle.into(), "kernel-read".into())
            .await
            .expect("held run")
            .phase,
        "paused"
    );
    assert_eq!(
        wire(
            handle,
            Some(&scope),
            json!({"type":"resume_run","target":target,"pause_id":"review"})
        )
        .await["receipt"]["state"],
        "resumed"
    );
    let mut binding = review["binding"].clone();
    binding["target"] = foreign.clone();
    let expiry = (now().expect("clock") + 120).to_string();
    assert_eq!(
        wire(
            handle,
            Some(&scope),
            json!({"type":"approve_tool","binding":binding,"expires_unix":expiry})
        )
        .await["code"],
        "forbidden"
    );
    assert_eq!(
        wire(
            handle,
            Some(&scope),
            json!({"type":"approve_tool","binding":review["binding"],"expires_unix":expiry})
        )
        .await["type"],
        "tool_approved"
    );
    let mut run = api::inspect_run(handle.into(), "kernel-read".into())
        .await
        .expect("authorized pending run");
    for _ in 0..3 {
        if run.phase == "completed" {
            break;
        }
        run = step(handle, &run)
            .await
            .expect("commit approved read and final response");
    }
    assert_eq!(run.phase, "completed");
    assert_eq!(model.calls.load(Ordering::SeqCst), 2);
    let events = wire(
        handle,
        Some(&scope),
        json!({"type":"reconnect","target":target,"limit":100}),
    )
    .await;
    assert_eq!(events["page"]["target"], target);
    assert_eq!(
        fs::read_to_string(path.join("note.txt")).expect("original"),
        "actual fixture data"
    );

    // An advance must expose the same authorized view as an explicit inspect.
    let model = install_tool(
        handle,
        false,
        "read_file",
        json!({"path":"quote.txt"}),
        "fixture final",
    )
    .await;
    let target = json!({"thread_id":"thread:alpha","run_id":"kernel-quoted"});
    let start=wire(handle,Some(&scope),json!({"type":"start_quoted_run","target":target,"instruction":"Quote the selected file","paths":["quote.txt"]})).await;
    assert_eq!(start["phase"], "ready");
    let initial = api::inspect_run(handle.into(), "kernel-quoted".into())
        .await
        .expect("scoped initial state");
    let proposal = step(handle, &initial).await.expect("committed proposal");
    assert_eq!(proposal.phase, "tools_pending");
    assert_eq!(
        proposal.pending.len(),
        1,
        "advance lost the pending quotation approval"
    );
    let op = &proposal.pending[0];
    assert!(step(handle, &proposal).await.is_err());
    let approved = api::approve_tool(
        handle.into(),
        "kernel-quoted".into(),
        op.operation_id.clone(),
        op.argument_digest.clone(),
    )
    .await
    .expect("owner approval");
    let read = step(handle, &approved).await.expect("approved read");
    let final_view = step(handle, &read).await.expect("authorized exact answer");
    assert_eq!(final_view.final_text.as_deref(), Some("fixture final"));
    assert_eq!(model.calls.load(Ordering::SeqCst), 2);
    fs::write(path.join("quote.txt"), "replaced").expect("replace source");
    assert!(
        api::inspect_run(handle.into(), "kernel-quoted".into())
            .await
            .is_err()
    );
    let waiting = install(handle, true).await;
    let target = json!({"thread_id":"thread:beta","run_id":"kernel-wait"});
    assert_eq!(
        wire(
            handle,
            Some(&scope),
            json!({"type":"start_run","target":target,"instruction":"Wait"})
        )
        .await["phase"],
        "ready"
    );
    let run = api::inspect_run(handle.into(), "kernel-wait".into())
        .await
        .expect("waiting run");
    let h = handle.to_owned();
    let active = tokio::spawn(async move { step(&h, &run).await });
    bounded(waiting.started.notified()).await;
    let enqueue = json!({"type":"queue_input","target":target,"input_id":"mid-model","text":"new user instruction"});
    let receipt = bounded(wire(handle, Some(&scope), enqueue.clone())).await;
    assert_eq!(receipt["receipt"]["state"], "queued");
    assert_eq!(
        bounded(wire(handle, Some(&scope), enqueue.clone())).await,
        receipt
    );
    assert_eq!(
        bounded(wire(handle, Some(&stale), enqueue.clone())).await["code"],
        "forbidden"
    );
    let mut wrong_thread = enqueue.clone();
    wrong_thread["target"]["thread_id"] = "thread:alpha".into();
    assert_eq!(
        bounded(wire(handle, Some(&scope), wrong_thread)).await["code"],
        "forbidden"
    );
    assert!(
        !active.is_finished(),
        "in-flight model must stay active during durable user input"
    );
    let pause = json!({"type":"pause_run","target":target,"pause_id":"in-flight"});
    assert_eq!(
        bounded(wire(handle, Some(&scope), pause.clone())).await["receipt"]["state"],
        "requested"
    );
    assert_eq!(
        bounded(wire(handle, Some(&scope), pause.clone())).await["receipt"]["state"],
        "requested"
    );
    let mut wrong_pause = pause;
    wrong_pause["target"]["thread_id"] = "thread:alpha".into();
    assert_eq!(
        bounded(wire(handle, Some(&scope), wrong_pause)).await["code"],
        "forbidden"
    );
    assert!(
        !active.is_finished(),
        "a pending pause must not kill a running inference"
    );
    let wrong = wire(
        handle,
        None,
        json!({"type":"cancel_run","target":{"thread_id":"thread:alpha","run_id":"kernel-wait"}}),
    );
    tokio::pin!(wrong);
    assert!(
        tokio::time::timeout(Duration::from_millis(75), &mut wrong)
            .await
            .is_err(),
        "wrong thread must not interrupt the model"
    );
    let right = wire(handle, None, json!({"type":"cancel_run","target":target}));
    let (wrong, right) = bounded(async { tokio::join!(wrong, right) }).await;
    assert_eq!(wrong["code"], "forbidden");
    assert_eq!(right["phase"], "cancelled");
    let _ = bounded(active).await.expect("waiting task terminated");
    let receipt = wire(
        handle,
        Some(&scope),
        json!({"type":"input_status","target":target,"input_id":"mid-model"}),
    )
    .await;
    assert_eq!(receipt["receipt"]["state"], "discarded");
    assert_eq!(receipt["receipt"]["terminal_phase"], "cancelled");
    let control = wire(
        handle,
        Some(&scope),
        json!({"type":"run_control","target":target}),
    )
    .await;
    assert_eq!(control["snapshot"]["queued_inputs"], 0);
    let pause = wire(
        handle,
        Some(&scope),
        json!({"type":"pause_status","target":target,"pause_id":"in-flight"}),
    )
    .await;
    assert_eq!(pause["receipt"]["state"], "ended");
    assert_eq!(waiting.calls.load(Ordering::SeqCst), 1);
}
