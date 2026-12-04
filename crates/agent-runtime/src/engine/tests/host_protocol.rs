use super::*;
use orange_protocol::agent_host::{
    Command, EventClass, HostCode, HostPhase, HostRequest, OperationId, Outcome, RunId, RunRef,
    ThreadId,
};
fn thread(name: &str) -> ThreadId {
    ThreadId::try_from(format!("thread:{name}")).expect("explicit thread")
}
fn target(t: &ThreadId, id: &str) -> RunRef {
    RunRef {
        thread_id: t.clone(),
        run_id: RunId::try_from(id.to_owned()).expect("run identifier"),
    }
}
fn command(c: Command) -> HostRequest {
    HostRequest {
        schema_version: 1,
        command: c,
    }
}
fn create(j: &mut Journal, cfg: &RunConfig, t: &ThreadId) {
    j.host_request(
        &cfg.owner,
        Some(cfg),
        None,
        &command(Command::CreateThread {
            thread_id: t.clone(),
        }),
    )
    .expect("create named thread");
}
fn start(j: &mut Journal, cfg: &RunConfig, g: &WorkspaceGrant, r: &RunRef) {
    let outcome = j
        .host_request(
            &cfg.owner,
            Some(cfg),
            Some(g),
            &command(Command::StartRun {
                target: r.clone(),
                instruction: "Read note.txt".into(),
            }),
        )
        .expect("bound Run");
    assert!(matches!(
        outcome,
        Outcome::RunReceipt {
            phase: HostPhase::Ready,
            ..
        }
    ));
}
#[tokio::test]
async fn reviewed_tool_is_bound_to_thread_run_step_invocation_arguments_environment_and_policy() {
    let f = Fixture::new();
    let mut j = f.open();
    let a = thread("one");
    let b = thread("two");
    create(&mut j, &f.config, &a);
    create(&mut j, &f.config, &b);
    create(&mut j, &f.config, &a);
    let r = target(&a, &f.config.run_id);
    start(&mut j, &f.config, &f.grant, &r);
    start(&mut j, &f.config, &f.grant, &r);
    let second = RunConfig {
        run_id: "second".into(),
        ..f.config.clone()
    };
    let s = target(&a, "second");
    start(&mut j, &second, &f.grant, &s);
    let other = RunConfig {
        run_id: "third".into(),
        ..f.config.clone()
    };
    let foreign = target(&b, "third");
    start(&mut j, &other, &f.grant, &foreign);
    let different = target(&b, &f.config.run_id);
    assert!(matches!(
        j.host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &command(Command::StartRun {
                target: different.clone(),
                instruction: "Read note.txt".into()
            })
        ),
        Err(HostCode::Conflict)
    ));
    let model = ScriptedModel::new(vec![
        tools(vec![call("c", "read_file", json!({"path":"note.txt"}))]),
        final_response(),
    ]);
    let (_stop, rx) = watch::channel(false);
    let pending = j
        .advance_agent("alice", &f.config.run_id, &f.grant, &model, rx.clone())
        .await
        .expect("model proposed one file read");
    let op = OperationId::try_from(pending.pending[0].operation_id.clone())
        .expect("actual durable operation");
    let review = j
        .host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &command(Command::ReviewTool {
                target: r.clone(),
                operation_id: op,
            }),
        )
        .expect("read the actual proposal");
    let Outcome::ToolReview { binding, arguments } = review else {
        panic!("tool review required")
    };
    assert_eq!(binding.tool_name, "read_file");
    assert_eq!(arguments["path"], "note.txt");
    let expiry = (f.config.deadline_unix - 1).to_string();
    let approve = |binding| {
        command(Command::ApproveTool {
            binding,
            expires_unix: expiry.clone(),
        })
    };
    for which in 0..8 {
        let mut wrong = binding.clone();
        match which {
            0 => wrong.target = different.clone(),
            1 => wrong.target = s.clone(),
            2 => {
                wrong.invocation_id = "different"
                    .to_owned()
                    .try_into()
                    .expect("fixture invocation")
            }
            3 => {
                wrong.step_id = format!("step-{}", "f".repeat(64))
                    .try_into()
                    .expect("fixture step")
            }
            4 => wrong.argument_sha256 = "d".repeat(64),
            5 => wrong.environment = "elsewhere".into(),
            6 => wrong.policy_id = "different".into(),
            _ => wrong.tool_execution_sha256 = "c".repeat(64),
        }
        assert!(
            j.host_request(
                &f.config.owner,
                Some(&f.config),
                Some(&f.grant),
                &approve(wrong)
            )
            .is_err(),
            "altered binding {which}"
        );
    }
    assert!(
        j.host_request(
            &other.owner,
            Some(&other),
            None,
            &command(Command::CancelRun { target: different })
        )
        .is_err()
    );
    assert_eq!(
        j.connection
            .query_row("SELECT count(*) FROM approvals", [], |r| r.get::<_, i64>(0))
            .expect("no cross-thread approval"),
        0
    );
    j.host_request(
        &f.config.owner,
        Some(&f.config),
        Some(&f.grant),
        &approve(binding.clone()),
    )
    .expect("explicit matching approval");
    j.host_request(
        &f.config.owner,
        Some(&f.config),
        Some(&f.grant),
        &approve(binding),
    )
    .expect("same approval receipt");
    j.advance_agent("alice", &f.config.run_id, &f.grant, &model, rx.clone())
        .await
        .expect("one approved file read");
    let done = j
        .advance_agent("alice", &f.config.run_id, &f.grant, &model, rx)
        .await
        .expect("final response");
    assert_eq!(done.phase, Phase::Completed);
    assert_eq!(
        j.connection
            .query_row(
                "SELECT count(*) FROM operations WHERE state='succeeded'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .expect("one read"),
        1
    );
    let Outcome::Events { page } = j
        .host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &command(Command::Reconnect {
                target: r.clone(),
                cursor: None,
                limit: 100,
            }),
        )
        .expect("replay linked steps")
    else {
        panic!("event page")
    };
    let model_events: Vec<_> = page
        .events
        .iter()
        .filter(|e| {
            matches!(
                e.event_name.as_str(),
                "model.dispatched" | "model.committed"
            )
        })
        .collect();
    assert_eq!(model_events.len(), 4);
    for pair in model_events.chunks_exact(2) {
        assert_eq!(pair[0].invocation_id, pair[1].invocation_id);
        assert_eq!(pair[0].step_id, pair[1].step_id);
        assert!(pair[0].step_id.is_some());
    }
    assert_ne!(model_events[0].step_id, model_events[2].step_id);
    let stop = command(Command::CancelRun {
        target: foreign.clone(),
    });
    for _ in 0..2 {
        assert!(matches!(
            j.host_request(&other.owner, Some(&other), None, &stop),
            Ok(Outcome::CancellationRecorded {
                phase: HostPhase::Cancelled,
                ..
            })
        ))
    }
    assert_eq!(
        j.connection
            .query_row(
                "SELECT count(*) FROM events WHERE run_id='third' AND kind='run.cancelled'",
                [],
                |r| r.get::<_, i64>(0)
            )
            .expect("one cancel event"),
        1
    );
}

#[test]
fn reconnect_cursor_is_scoped_freezes_the_page_and_skips_no_later_unknown_event() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    let r = RunRef::legacy(f.config.run_id.clone().try_into().expect("legacy run"));
    let cmd = |target: RunRef, cursor, limit| {
        command(Command::Reconnect {
            target,
            cursor,
            limit,
        })
    };
    j.connection
        .execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'future.observed')",
            [r.run_id.as_str()],
        )
        .expect("future event");
    let Outcome::Events { page: first } = j
        .host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &cmd(r.clone(), None, 1),
        )
        .expect("first page")
    else {
        panic!("page")
    };
    let next = first.next_page.expect("existing second event");
    j.connection
        .execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'future.appended')",
            [r.run_id.as_str()],
        )
        .expect("after anchor");
    let Outcome::Events { page: fixed } = j
        .host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &cmd(r.clone(), Some(next.clone()), 100),
        )
        .expect("bounded page")
    else {
        panic!("page")
    };
    assert!(fixed.next_page.is_none());
    assert_eq!(
        fixed.events.last().expect("anchored event").event_name,
        "future.observed"
    );
    let Outcome::Events { page: resume } = j
        .host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &cmd(r.clone(), Some(fixed.resume), 100),
        )
        .expect("reconnect")
    else {
        panic!("page")
    };
    assert_eq!(resume.events.len(), 1);
    assert_eq!(resume.events[0].class, EventClass::Unrecognized);
    assert_eq!(resume.events[0].event_name, "future.appended");
    let mut bad = next.clone();
    bad.target = target(&thread("other"), r.run_id.as_str());
    assert!(matches!(
        j.host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &cmd(r.clone(), Some(bad), 1)
        ),
        Err(HostCode::InvalidCursor)
    ));
    let mut bad = next;
    bad.through = Some("9223372036854775807".into());
    assert!(matches!(
        j.host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &cmd(r.clone(), Some(bad), 1)
        ),
        Err(HostCode::InvalidCursor)
    ));
    f.grant.request_revoke();
    assert!(matches!(
        j.host_request(
            &f.config.owner,
            Some(&f.config),
            Some(&f.grant),
            &cmd(r, None, 1)
        ),
        Err(HostCode::Forbidden)
    ));
}

#[test]
fn published_wire_inputs_bind_cross_language_ids_and_distinguish_version_and_cursor_errors() {
    use orange_protocol::agent_host::{HostReply, InvocationId};
    let fixture: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../contracts/fixtures/agent-host.v1.json"
    ))
    .expect("wire fixture");
    let mut schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../contracts/json-schema/agent-host.v1.json"
    ))
    .expect("wire contract");
    schema["$ref"] = "#/$defs/HostRequest".into();
    let requests = jsonschema::validator_for(&schema).expect("request schema");
    for v in fixture["valid"].as_array().expect("requests") {
        assert!(requests.is_valid(v));
        let typed = HostRequest::decode(&serde_json::to_vec(v).expect("request bytes"))
            .expect("typed request");
        assert_eq!(serde_json::to_value(typed).expect("wire roundtrip"), *v);
    }
    for v in fixture["rejected"].as_array().expect("negative requests") {
        let code = HostRequest::decode(&serde_json::to_vec(&v["payload"]).expect("negative bytes"))
            .expect_err("denied command");
        assert_eq!(serde_json::to_value(code).expect("code"), v["code"]);
    }
    let request = HostRequest::decode(&serde_json::to_vec(&fixture["valid"][4]).expect("binding"))
        .expect("approval");
    let Command::ApproveTool { binding, .. } = request.command else {
        panic!("approval")
    };
    let owner = fixture["owner"].as_str().expect("owner");
    assert_eq!(
        binding
            .target
            .operation_step(owner, &binding.invocation_id, &binding.operation_id)
            .expect("operation step"),
        binding.step_id
    );
    assert_eq!(
        binding
            .target
            .model_step(
                owner,
                &InvocationId::try_from("inv-1".to_string()).expect("invocation")
            )
            .expect("model step")
            .as_str(),
        fixture["model_step"].as_str().expect("independent hash")
    );
    schema["$ref"] = "#/$defs/HostReply".into();
    let replies = jsonschema::validator_for(&schema).expect("reply schema");
    let mut data =
        serde_json::to_value(HostReply::new(Outcome::ToolApproved { binding })).expect("reply");
    assert!(replies.is_valid(&data));
    data["result"]["dispatch_now"] = true.into();
    assert!(!replies.is_valid(&data));
}

#[test]
fn missing_new_model_identity_fails_before_boot_and_legacy_thread_attachment_is_immutable() {
    let f = Fixture::new();
    let mut j = f.open();
    f.start(&mut j);
    assert!(
        j.connection
            .execute(
                "UPDATE agent_thread_runs SET thread_id='thread:different' WHERE run_id=?",
                [&f.config.run_id]
            )
            .is_err()
    );
    assert!(
        j.connection
            .execute(
                "UPDATE runs SET owner='other' WHERE run_id=?",
                [&f.config.run_id]
            )
            .is_err()
    );
    let epoch = j
        .connection
        .query_row("SELECT epoch FROM runtime_host", [], |r| r.get::<_, i64>(0))
        .expect("epoch");
    j.connection
        .execute(
            "INSERT INTO events(run_id,kind) VALUES(?,'model.dispatched')",
            [&f.config.run_id],
        )
        .expect("unlinked corrupt event fixture");
    drop(j);
    let path = f.private.path().join("journal.sqlite");
    assert!(matches!(
        Journal::open(&path),
        Err(JournalError::UnsupportedVersion)
    ));
    let db = rusqlite::Connection::open(&path).expect("inspect rejected snapshot");
    assert_eq!(
        db.query_row("SELECT epoch FROM runtime_host", [], |r| r.get::<_, i64>(0))
            .expect("no boot"),
        epoch
    );
}

#[test]
fn kernel_locates_only_the_current_owners_authorized_run_across_active_and_closed_hosts() {
    use crate::{
        checkpoints::CheckpointReader,
        kernel::{AgentKernel, HostContext},
    };
    let f = Fixture::new();
    let mut journal = f.open();
    let thread = thread("durable");
    let r = target(&thread, &f.config.run_id);
    create(&mut journal, &f.config, &thread);
    start(&mut journal, &f.config, &f.grant, &r);
    let locate = command(Command::LocateRun {
        run_id: r.run_id.clone(),
    });
    let context = HostContext {
        owner: &f.config.owner,
        new_run: None,
        workspace: Some(&f.grant),
    };
    let verify = |kernel: &mut dyn AgentKernel| {
        assert!(
            matches!(kernel.execute(context,&locate),Ok(Outcome::RunReceipt{target,phase:HostPhase::Ready}) if target==r)
        );
        assert_eq!(
            kernel
                .execute(
                    HostContext {
                        owner: "other",
                        ..context
                    },
                    &locate
                )
                .expect_err("different owner"),
            HostCode::Forbidden
        );
        assert_eq!(
            kernel
                .execute(
                    HostContext {
                        workspace: None,
                        ..context
                    },
                    &locate
                )
                .expect_err("missing grant"),
            HostCode::Forbidden
        );
    };
    verify(&mut journal);
    drop(journal);
    let mut closed = CheckpointReader::open(&f.private.path().join("journal.sqlite"))
        .expect("reopen without acquiring writer authority");
    verify(&mut closed);
    assert_eq!(
        closed
            .execute(context, &command(Command::CancelRun { target: r }))
            .expect_err("closed reader rejects mutation"),
        HostCode::UnsupportedAction
    );
}
