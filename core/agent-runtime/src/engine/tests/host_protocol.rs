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
        "../../../../../server/contracts/fixtures/agent-host.v1.json"
    ))
    .expect("wire fixture");
    let mut schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/agent-host.v1.json"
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

mod input_tests {
    use super::*;
    use orange_protocol::agent_host::{InputId, InputState};
    fn input(s: &str) -> InputId {
        s.to_owned().try_into().expect("input id")
    }
    fn snapshot(
        j: &mut Journal,
        f: &Fixture,
        r: &RunRef,
    ) -> orange_protocol::agent_host::RunControl {
        match j
            .host_request(
                &f.config.owner,
                None,
                Some(&f.grant),
                &command(Command::RunControl { target: r.clone() }),
            )
            .expect("authorized control snapshot")
        {
            Outcome::Control { snapshot } => snapshot,
            _ => panic!("control snapshot required"),
        }
    }
    #[tokio::test]
    async fn input_during_model_dispatch_is_fenced_persisted_and_applied_to_the_next_step_once() {
        let f = Fixture::new();
        let mut j = f.open();
        let t = thread("input");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &f.grant, &r);
        let sender = j
            .input_sender(&f.config.owner, &r, &f.grant)
            .expect("separate writer capability");
        let other = target(&thread("elsewhere"), &f.config.run_id);
        assert!(matches!(
            j.input_sender(&f.config.owner, &other, &f.grant),
            Err(HostCode::Forbidden)
        ));
        struct SubmitDuringModel {
            sender: input_queue::InputSender,
        }
        impl ModelGateway for SubmitDuringModel {
            fn generate<'a>(
                &'a self,
                req: &'a GenerateRequest,
                _: watch::Receiver<bool>,
            ) -> ModelFuture<'a> {
                Box::pin(async move {
                    assert!(!req.messages.iter().any(|m| m.content.contains("late goal")));
                    std::thread::scope(|s| {
                        s.spawn(|| {
                            let id = input("late");
                            let first = self
                                .sender
                                .queue(&id, "late goal")
                                .expect("queue on another connection during generation");
                            assert_eq!(first.state, InputState::Queued);
                            assert_eq!(
                                self.sender
                                    .queue(&id, "late goal")
                                    .expect("lost reply")
                                    .state,
                                InputState::Queued
                            );
                            assert_eq!(
                                self.sender
                                    .queue(&id, "another goal")
                                    .expect_err("changed replay"),
                                HostCode::Conflict
                            );
                        })
                        .join()
                        .expect("queue thread")
                    });
                    Ok(final_response())
                })
            }
        }
        let model = SubmitDuringModel { sender };
        let (_stop, rx) = watch::channel(false);
        let step = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &model, rx.clone())
            .await
            .expect("first response committed");
        assert_eq!(step.phase, Phase::Ready);
        assert!(step.final_text.is_none());
        let state = snapshot(&mut j, &f, &r);
        assert_eq!(
            (
                state.queued_inputs,
                state.model_invocations,
                state.committed_model_responses
            ),
            (1, 1, 1)
        );
        assert!(state.stop_reason.is_none());
        drop(j);
        assert_eq!(
            model
                .sender
                .queue(&input("fresh"), "after host close")
                .expect_err("stale writer"),
            HostCode::Forbidden
        );
        let mut j = f.open();
        let next = ScriptedModel::new(vec![final_response()]);
        let done = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &next, rx)
            .await
            .expect("second invocation");
        assert_eq!(done.phase, Phase::Completed);
        assert_eq!(
            next.requests.lock().expect("requests")[0]
                .messages
                .iter()
                .filter(|m| m.role == Role::User && m.content == "late goal")
                .count(),
            1
        );
        let again = j
            .input_sender("alice", &r, &f.grant)
            .expect("receipt retry endpoint");
        let receipt = again
            .queue(&input("late"), "late goal")
            .expect("terminal exact replay");
        assert_eq!(receipt.state, InputState::Applied);
        assert!(receipt.invocation_id.is_some());
        assert_eq!(
            again
                .queue(&input("other"), "fresh")
                .expect_err("new in closed run"),
            HostCode::RunClosed
        );
        let state = snapshot(&mut j, &f, &r);
        assert_eq!(state.committed_model_responses, 2);
        assert_eq!(state.queued_inputs, 0);
        assert_eq!(state.stop_reason.as_deref(), Some("completed"));
        let counts:(i64,i64,i64)=j.connection.query_row("SELECT count(*),count(body),(SELECT count(*) FROM events WHERE kind='input.applied') FROM agent_run_inputs",[],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?))).expect("input storage");
        assert_eq!(counts, (1, 0, 1));
    }
    #[test]
    fn pending_input_limits_and_revocation_scrub_the_body_without_leaking_receipts() {
        let f = Fixture::new();
        let mut j = f.open();
        let t = thread("limits");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &f.grant, &r);
        let sender = j
            .input_sender("alice", &r, &f.grant)
            .expect("authorized writer");
        assert_eq!(
            sender
                .queue(&input("unicode"), &"界".repeat(2731))
                .expect_err("UTF-8 bound"),
            HostCode::InvalidRequest
        );
        for n in 0..8 {
            sender
                .queue(&input(&format!("i{n}")), "private goal")
                .expect("bounded queue");
        }
        assert_eq!(
            sender.queue(&input("extra"), "one more").expect_err("full"),
            HostCode::QueueFull
        );
        let state = snapshot(&mut j, &f, &r);
        assert_eq!(state.queued_inputs, 8);
        assert_eq!(state.max_steps, f.config.max_steps);
        let q = command(Command::InputStatus {
            target: r.clone(),
            input_id: input("i0"),
        });
        assert_eq!(
            j.host_request("another", None, Some(&f.grant), &q)
                .expect_err("different owner"),
            HostCode::Forbidden
        );
        j.host_request(
            "alice",
            None,
            None,
            &command(Command::CancelRun { target: r.clone() }),
        )
        .expect("cancel");
        let count:i64=j.connection.query_row("SELECT count(*) FROM agent_run_inputs WHERE state='discarded' AND body IS NULL AND disposition='cancelled'",[],|r|r.get(0)).expect("scrub");
        assert_eq!(count, 8);
        let receipt = sender
            .queue(&input("i0"), "private goal")
            .expect("replay original discarded input");
        assert_eq!(receipt.state, InputState::Discarded);
        f.grant.request_revoke();
        assert_eq!(
            sender
                .queue(&input("i0"), "private goal")
                .expect_err("revoked"),
            HostCode::Forbidden
        );
        assert_eq!(
            j.host_request("alice", None, Some(&f.grant), &q)
                .expect_err("revoked receipt"),
            HostCode::Forbidden
        );
    }

    #[tokio::test]
    async fn a_changed_queued_body_or_an_exhausted_budget_never_reaches_the_model() {
        for damaged in [false, true] {
            let mut f = Fixture::new();
            f.config.max_invocations = 1;
            let mut j = f.open();
            let t = thread("stale");
            let r = target(&t, &f.config.run_id);
            create(&mut j, &f.config, &t);
            start(&mut j, &f.config, &f.grant, &r);
            let sender = j.input_sender("alice", &r, &f.grant).expect("sender");
            let (_stop, rx) = watch::channel(false);
            if !damaged {
                let first = ScriptedModel::new(vec![tools(vec![call(
                    "first",
                    "read_file",
                    json!({"path":"note.txt"}),
                )])]);
                let v = j
                    .advance_agent("alice", &f.config.run_id, &f.grant, &first, rx.clone())
                    .await
                    .expect("one model invocation");
                let op = &v.pending[0].operation_id;
                j.approve_agent_tool(
                    "alice",
                    &f.config.run_id,
                    op,
                    f.config.deadline_unix - 1,
                    &f.grant,
                )
                .expect("one authorized read");
                j.advance_agent("alice", &f.config.run_id, &f.grant, &first, rx.clone())
                    .await
                    .expect("apply read without another model invocation");
            }
            sender
                .queue(&input("protected"), "original user instruction")
                .expect("accepted");
            if damaged {
                // Simulate an inconsistent restored row with a different body but its original digest.
                let trigger: String = j
                    .connection
                    .query_row(
                        "SELECT sql FROM sqlite_schema WHERE name='transition_agent_input'",
                        [],
                        |r| r.get(0),
                    )
                    .expect("trigger");
                j.connection.execute_batch("DROP TRIGGER transition_agent_input;UPDATE agent_run_inputs SET body='changed'").expect("corrupt fixture");
                j.connection
                    .execute_batch(&trigger)
                    .expect("restore schema");
            }
            let never = ScriptedModel::new(vec![]);
            let result = j
                .advance_agent("alice", &f.config.run_id, &f.grant, &never, rx)
                .await;
            if damaged {
                assert!(matches!(result, Err(EngineError::RecoveryRequired)));
                let control = snapshot(&mut j, &f, &r);
                assert_eq!(control.stop_reason.as_deref(), Some("recovery_required"));
                assert_eq!(control.queued_inputs, 0);
            } else {
                assert_eq!(result.expect("budget boundary").phase, Phase::Limited);
                assert_eq!(
                    snapshot(&mut j, &f, &r).stop_reason.as_deref(),
                    Some("execution_budget")
                );
                assert_eq!(
                    sender
                        .queue(&input("protected"), "original user instruction")
                        .expect("receipt")
                        .state,
                    InputState::Discarded
                );
            }
            assert_eq!(never.calls.load(Ordering::SeqCst), 0);
        }
    }

    #[test]
    fn durable_workspace_withdrawal_invalidates_live_sender_and_scrubs_pending_text() {
        let mut f = Fixture::new();
        let mut j = f.open();
        let ws = j
            .authorize_workspace("alice", "input-scope", f.workspace.path(), &f.config.policy)
            .expect("registered workspace");
        let grant = j
            .open_workspace("alice", &ws.workspace_id)
            .expect("authorized scope");
        f.config.environment = grant.environment().to_owned();
        let t = thread("registered");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &grant, &r);
        let sender = j.input_sender("alice", &r, &grant).expect("sender");
        sender
            .queue(&input("selected"), "private pending update")
            .expect("queue input");
        j.revoke_workspace("alice", &ws.workspace_id, &ws.version)
            .expect("durable withdrawal");
        assert_eq!(
            sender
                .queue(&input("selected"), "private pending update")
                .expect_err("withdrawal"),
            HostCode::Forbidden
        );
        let summary: (String, Option<String>) = j
            .connection
            .query_row(
                "SELECT state,body FROM agent_run_inputs WHERE input_id='selected'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("retained receipt");
        assert_eq!(summary, ("discarded".to_owned(), None));
    }

    #[test]
    fn input_history_reopens_without_text_or_writer_epoch_and_keeps_old_pages_stable() {
        use crate::{
            checkpoints::CheckpointReader,
            kernel::{AgentKernel, HostContext},
        };
        use orange_protocol::agent_host::{InputHistoryCursor, InputHistoryPage};
        let f = Fixture::new();
        let mut j = f.open();
        let t = thread("history");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &f.grant, &r);
        let sender = j.input_sender("alice", &r, &f.grant).expect("sender");
        let enqueue = |id: &str| {
            sender
                .queue(&input(id), "private user amendment")
                .expect("queue")
        };
        for name in ["a", "b", "c"] {
            enqueue(name);
        }
        let read_page = |kernel: &mut dyn AgentKernel,
                         cursor: Option<InputHistoryCursor>|
         -> InputHistoryPage {
            let ctx = HostContext {
                owner: "alice",
                new_run: None,
                workspace: Some(&f.grant),
            };
            let req = command(Command::InputHistory {
                target: r.clone(),
                cursor,
                limit: 2,
            });
            let Outcome::InputHistory { page } = kernel.execute(ctx, &req).expect("scoped history")
            else {
                panic!("expected receipts")
            };
            assert!(
                !serde_json::to_string(&page)
                    .expect("serialize")
                    .contains("private user amendment")
            );
            page
        };
        let page = read_page(&mut j, None);
        assert_eq!(
            page.receipts
                .iter()
                .map(|x| x.input_id.as_str())
                .collect::<Vec<_>>(),
            ["c", "b"]
        );
        let cursor = page.next.expect("one older input");
        enqueue("d");
        let end = read_page(&mut j, Some(cursor.clone()));
        assert_eq!(end.receipts.len(), 1);
        assert_eq!(end.receipts[0].input_id.as_str(), "a");
        assert!(end.next.is_none());
        let wrong = command(Command::InputHistory {
            target: r.clone(),
            cursor: Some(InputHistoryCursor {
                target: target(&thread("foreign"), r.run_id.as_str()),
                ..cursor.clone()
            }),
            limit: 2,
        });
        assert_eq!(
            j.host_request("alice", None, Some(&f.grant), &wrong)
                .expect_err("cursor scope"),
            HostCode::InvalidCursor
        );
        let unknown = command(Command::InputHistory {
            target: r.clone(),
            cursor: Some(InputHistoryCursor {
                before: input("absent"),
                ..cursor
            }),
            limit: 2,
        });
        assert_eq!(
            j.host_request("alice", None, Some(&f.grant), &unknown)
                .expect_err("unknown position"),
            HostCode::InvalidCursor
        );
        j.host_request(
            "alice",
            None,
            None,
            &command(Command::CancelRun { target: r.clone() }),
        )
        .expect("cancel");
        let epoch: i64 = j
            .connection
            .query_row("SELECT epoch FROM runtime_host", [], |row| row.get(0))
            .expect("epoch");
        drop(j);
        let path = f.private.path().join("journal.sqlite");
        let mut closed = CheckpointReader::open(&path).expect("closed host");
        let saved = read_page(&mut closed, None);
        assert_eq!(
            saved
                .receipts
                .iter()
                .map(|x| x.input_id.as_str())
                .collect::<Vec<_>>(),
            ["d", "c"]
        );
        assert!(
            saved
                .receipts
                .iter()
                .all(|x| x.state == InputState::Discarded)
        );
        drop(closed);
        let db =
            rusqlite::Connection::open_with_flags(path, rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY)
                .expect("inspect");
        assert_eq!(
            db.query_row("SELECT epoch FROM runtime_host", [], |row| row
                .get::<_, i64>(0))
                .expect("epoch"),
            epoch
        );
    }
}

mod tool_view_tests {
    use super::*;
    use orange_protocol::agent_host::{InvocationId, ReadTool, ToolViewChangeId};

    fn change(r: &RunRef, key: &str, rev: &str, tools: Vec<ReadTool>) -> HostRequest {
        command(Command::SelectToolView {
            target: r.clone(),
            change_id: ToolViewChangeId::try_from(key.to_owned()).expect("change"),
            expected_revision: rev.into(),
            tools,
        })
    }
    fn invoke(j: &mut Journal, f: &Fixture, req: &HostRequest) -> Result<Outcome, HostCode> {
        j.host_request(&f.config.owner, None, Some(&f.grant), req)
    }
    fn captured(
        j: &mut Journal,
        f: &Fixture,
        r: &RunRef,
        n: u32,
    ) -> orange_protocol::agent_host::CapturedToolView {
        let id: String = j
            .connection
            .query_row(
                "SELECT invocation FROM runtime_invocations WHERE run_id=? AND ordinal=?",
                params![r.run_id.as_str(), n],
                |row| row.get(0),
            )
            .expect("model invocation");
        match invoke(
            j,
            f,
            &command(Command::InvocationToolView {
                target: r.clone(),
                invocation_id: InvocationId::try_from(id).expect("invocation"),
            }),
        )
        .expect("frozen snapshot")
        {
            Outcome::InvocationToolView { view } => view,
            _ => panic!("expected snapshot"),
        }
    }
    #[tokio::test]
    async fn tool_selection_applies_only_to_later_dispatch_and_retains_original_approval() {
        let f = Fixture::new();
        let mut j = f.open();
        let t = thread("tools");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &f.grant, &r);
        let model = ScriptedModel::new(vec![
            tools(vec![call(
                "call-read",
                "read_file",
                json!({"path":"note.txt"}),
            )]),
            final_response(),
        ]);
        let (_stop, rx) = watch::channel(false);
        let v = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &model, rx.clone())
            .await
            .expect("initial model");
        let op: OperationId = v.pending[0]
            .operation_id
            .clone()
            .try_into()
            .expect("operation");
        let review = command(Command::ReviewTool {
            target: r.clone(),
            operation_id: op,
        });
        let Outcome::ToolReview { binding, .. } =
            invoke(&mut j, &f, &review).expect("frozen proposal")
        else {
            panic!("review")
        };
        let c = change(&r, "limit", "0", vec![ReadTool::SearchText]);
        let Outcome::ToolView { view } = invoke(&mut j, &f, &c).expect("narrow next dispatch")
        else {
            panic!("view")
        };
        assert_eq!(view.revision, "1");
        assert_eq!(view.tools, [ReadTool::SearchText]);
        assert!(matches!(invoke(&mut j,&f,&c),Ok(Outcome::ToolView{view}) if view.revision=="1"));
        assert_eq!(
            invoke(&mut j, &f, &change(&r, "different", "0", vec![])).expect_err("stale CAS"),
            HostCode::Conflict
        );
        assert_eq!(
            invoke(
                &mut j,
                &f,
                &change(&r, "limit", "0", vec![ReadTool::ReadFile])
            )
            .expect_err("key content changed"),
            HostCode::Conflict
        );
        let old = captured(&mut j, &f, &r, 1);
        assert_eq!(old.selection_revision.as_deref(), Some("0"));
        assert!(old.tools.iter().any(|x| x.name == "read_file"));
        let Outcome::ToolReview { binding: still, .. } =
            invoke(&mut j, &f, &review).expect("same operation")
        else {
            panic!("review")
        };
        assert_eq!(binding, still);
        invoke(
            &mut j,
            &f,
            &command(Command::ApproveTool {
                binding,
                expires_unix: (f.config.deadline_unix - 1).to_string(),
            }),
        )
        .expect("separate approval");
        j.advance_agent("alice", &f.config.run_id, &f.grant, &model, rx.clone())
            .await
            .expect("read");
        let done = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &model, rx)
            .await
            .expect("next model");
        assert_eq!(done.phase, Phase::Completed);
        let visible = captured(&mut j, &f, &r, 2);
        assert_eq!(visible.selection_revision.as_deref(), Some("1"));
        assert_eq!(visible.tools.len(), 1);
        assert_eq!(visible.tools[0].name, "search_text");
        assert_ne!(visible.document_sha256, old.document_sha256);
        let requests = model.requests.lock().expect("requests");
        assert_eq!(requests[1].tools.len(), 1);
        assert_eq!(requests[1].tools[0].name, "search_text");
        assert_eq!(
            invoke(&mut j, &f, &change(&r, "late", "1", vec![])).expect_err("closed"),
            HostCode::RunClosed
        );
    }
    #[tokio::test]
    async fn unadvertised_tools_and_revoked_workspace_have_no_effect() {
        for revoked in [false, true] {
            let f = Fixture::new();
            let mut j = f.open();
            let t = thread("deny");
            let r = target(&t, &f.config.run_id);
            create(&mut j, &f.config, &t);
            start(&mut j, &f.config, &f.grant, &r);
            let c = change(&r, "no-tools", "0", vec![]);
            invoke(&mut j, &f, &c).expect("explicitly empty model view");
            let model = ScriptedModel::new(vec![tools(vec![call(
                "unoffered",
                "read_file",
                json!({"path":"note.txt"}),
            )])]);
            let (_stop, rx) = watch::channel(false);
            if revoked {
                f.grant.request_revoke();
                assert_eq!(
                    invoke(&mut j, &f, &c).expect_err("revoked replay"),
                    HostCode::Forbidden
                );
            }
            let _ = j
                .advance_agent("alice", &f.config.run_id, &f.grant, &model, rx)
                .await;
            assert_eq!(
                j.connection
                    .query_row("SELECT count(*) FROM operations", [], |r| r
                        .get::<_, i64>(0))
                    .expect("effects"),
                0
            );
            assert_eq!(model.calls.load(Ordering::SeqCst), usize::from(!revoked));
            if !revoked {
                assert!(model.requests.lock().expect("requests")[0].tools.is_empty());
            }
        }
    }
}

mod pause_tests {
    use super::super::pause::PauseSender;
    use super::*;
    use orange_protocol::agent_host::{PauseId, PauseReceipt, PauseState};
    fn key(s: &str) -> PauseId {
        s.to_owned().try_into().expect("pause key")
    }
    fn send(j: &mut Journal, f: &Fixture, cmd: Command) -> Result<PauseReceipt, HostCode> {
        match j.host_request(&f.config.owner, None, Some(&f.grant), &command(cmd))? {
            Outcome::Pause { receipt } => Ok(receipt),
            _ => panic!("pause receipt"),
        }
    }
    fn paused(j: &mut Journal, f: &Fixture, target: &RunRef) -> Option<PauseReceipt> {
        match j
            .host_request(
                &f.config.owner,
                None,
                Some(&f.grant),
                &command(Command::ActivePause {
                    target: target.clone(),
                }),
            )
            .expect("authorized active pause")
        {
            Outcome::ActivePause { receipt, .. } => receipt,
            _ => panic!("active pause"),
        }
    }
    struct DuringModel {
        sender: PauseSender,
        entered: tokio::sync::Notify,
        abandon: bool,
    }
    impl ModelGateway for DuringModel {
        fn generate<'a>(
            &'a self,
            _: &'a GenerateRequest,
            _: watch::Receiver<bool>,
        ) -> ModelFuture<'a> {
            Box::pin(async move {
                let observed = std::thread::scope(|s| {
                    s.spawn(|| self.sender.request(&key("held")).expect("concurrent pause"))
                        .join()
                        .expect("pause thread")
                });
                assert_eq!(observed.state, PauseState::Requested);
                self.entered.notify_one();
                if self.abandon {
                    std::future::pending::<()>().await;
                }
                Ok(tools(vec![call(
                    "pause-read",
                    "read_file",
                    json!({"path":"note.txt"}),
                )]))
            })
        }
    }
    #[tokio::test]
    async fn in_flight_pause_waits_for_real_boundary_and_replayed_resume_cannot_release_a_later_pause()
     {
        let f = Fixture::new();
        let mut j = f.open();
        let t = thread("pauses");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &f.grant, &r);
        let model = DuringModel {
            sender: j.pause_sender("alice", &r, &f.grant).expect("pause handle"),
            entered: Default::default(),
            abandon: false,
        };
        let (_stop, rx) = watch::channel(false);
        let v = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &model, rx.clone())
            .await
            .expect("model responded");
        assert_eq!(v.phase, Phase::Paused);
        assert_eq!(v.invocations, 1);
        let receipt = paused(&mut j, &f, &r).expect("active");
        assert_eq!(receipt.state, PauseState::Paused);
        assert_eq!(receipt.pause_id, key("held"));
        let conflict = send(
            &mut j,
            &f,
            Command::PauseRun {
                target: r.clone(),
                pause_id: key("other"),
            },
        )
        .expect_err("no competing pause");
        assert_eq!(conflict, HostCode::Conflict);
        let op = v.pending[0].operation_id.clone();
        j.approve_agent_tool(
            "alice",
            &f.config.run_id,
            &op,
            f.config.deadline_unix - 1,
            &f.grant,
        )
        .expect("approve once");
        let next = ScriptedModel::new(vec![final_response()]);
        let blocked = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &next, rx.clone())
            .await
            .expect("paused view");
        assert_eq!(blocked.phase, Phase::Paused);
        assert_eq!(
            j.state("alice", &op).expect("state").as_deref(),
            Some("intended")
        );
        drop(j);
        assert_eq!(
            model
                .sender
                .request(&key("stale"))
                .expect_err("old writer handle"),
            HostCode::Forbidden
        );
        let mut j = f.open();
        assert_eq!(
            paused(&mut j, &f, &r).expect("recovered pause").pause_id,
            key("held")
        );
        let resume = |j: &mut Journal, id: &str| {
            send(
                j,
                &f,
                Command::ResumeRun {
                    target: r.clone(),
                    pause_id: key(id),
                },
            )
        };
        assert_eq!(
            resume(&mut j, "held").expect("resume").state,
            PauseState::Resumed
        );
        assert_eq!(
            send(
                &mut j,
                &f,
                Command::PauseRun {
                    target: r.clone(),
                    pause_id: key("later")
                }
            )
            .expect("second pause")
            .state,
            PauseState::Paused
        );
        assert_eq!(
            resume(&mut j, "held").expect("old replay").state,
            PauseState::Resumed
        );
        assert_eq!(
            paused(&mut j, &f, &r).expect("new pause").pause_id,
            key("later")
        );
        resume(&mut j, "later").expect("resume current");
        let read = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &next, rx.clone())
            .await
            .expect("one read");
        assert_eq!(read.phase, Phase::Ready);
        assert_eq!(
            j.advance_agent("alice", &f.config.run_id, &f.grant, &next, rx)
                .await
                .expect("final")
                .phase,
            Phase::Completed
        );
        assert_eq!(next.calls.load(Ordering::SeqCst), 1);
        let events: i64 = j
            .connection
            .query_row(
                "SELECT count(*) FROM events WHERE kind='operation.dispatching' AND operation_id=?",
                [&op],
                |r| r.get(0),
            )
            .expect("effects");
        assert_eq!(events, 1);
    }
    #[tokio::test]
    async fn dropped_model_with_pending_pause_is_recovery_required_and_is_never_redispatched() {
        let f = Fixture::new();
        let mut j = f.open();
        let t = thread("unknown");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &f.grant, &r);
        let model = DuringModel {
            sender: j.pause_sender("alice", &r, &f.grant).expect("pause handle"),
            entered: Default::default(),
            abandon: true,
        };
        let (_stop, rx) = watch::channel(false);
        {
            let future = j.advance_agent("alice", &f.config.run_id, &f.grant, &model, rx.clone());
            tokio::pin!(future);
            tokio::select! {_=model.entered.notified()=>{},_=&mut future=>panic!("in-flight result unexpectedly returned")};
        }
        assert_eq!(
            paused(&mut j, &f, &r).expect("not drained").state,
            PauseState::Requested
        );
        assert_eq!(
            send(
                &mut j,
                &f,
                Command::ResumeRun {
                    target: r.clone(),
                    pause_id: key("held")
                }
            )
            .expect_err("drain not confirmed"),
            HostCode::Busy
        );
        let never = ScriptedModel::new(vec![]);
        let next = j
            .advance_agent("alice", &f.config.run_id, &f.grant, &never, rx)
            .await
            .expect("uncertain");
        assert_eq!(next.phase, Phase::RecoveryRequired);
        assert_eq!(never.calls.load(Ordering::SeqCst), 0);
        let receipt = super::super::pause::receipt(&j.connection, &r, &key("held"))
            .expect("retained disposition");
        assert_eq!(receipt.state, PauseState::Ended);
        assert_eq!(receipt.end_reason.as_deref(), Some("recovery_required"));
    }
    #[tokio::test]
    async fn a_persisted_pause_never_extends_the_original_deadline() {
        let mut f = Fixture::new();
        let mut j = f.open();
        f.config.deadline_unix = now().expect("clock") + 3;
        let t = thread("deadline");
        let r = target(&t, &f.config.run_id);
        create(&mut j, &f.config, &t);
        start(&mut j, &f.config, &f.grant, &r);
        send(
            &mut j,
            &f,
            Command::PauseRun {
                target: r.clone(),
                pause_id: key("deadline"),
            },
        )
        .expect("pause");
        drop(j);
        while now().expect("clock") < f.config.deadline_unix {
            tokio::time::sleep(std::time::Duration::from_millis(30)).await;
        }
        let mut j = f.open();
        let end = send(
            &mut j,
            &f,
            Command::ResumeRun {
                target: r.clone(),
                pause_id: key("deadline"),
            },
        )
        .expect("ended by deadline");
        assert_eq!(end.state, PauseState::Ended);
        assert_eq!(end.end_reason.as_deref(), Some("limited"));
        let view = j.agent_view("alice", &f.config.run_id).expect("final");
        assert_eq!(view.phase, Phase::Limited);
        assert_eq!(view.invocations, 0);
    }

    #[test]
    fn dispatching_file_read_is_not_acknowledged_as_paused_until_its_receipt_is_durable() {
        let rt = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .max_blocking_threads(1)
            .build()
            .expect("isolated runtime");
        rt.block_on(async{
            for abandon in [false,true] {
                let f=Fixture::new();let mut j=f.open();let t=thread("file-pause");let r=target(&t,&f.config.run_id);
                create(&mut j,&f.config,&t);start(&mut j,&f.config,&f.grant,&r);
                let model=ScriptedModel::new(vec![tools(vec![call("file","read_file",json!({"path":"note.txt"}))]),final_response()]);
                let (_stop,rx)=watch::channel(false);
                let proposed=j.advance_agent("alice",&f.config.run_id,&f.grant,&model,rx.clone()).await.expect("proposal");
                let op=&proposed.pending[0].operation_id;
                j.approve_agent_tool("alice",&f.config.run_id,op,f.config.deadline_unix-1,&f.grant).expect("approved");
                let sender=j.pause_sender("alice",&r,&f.grant).expect("external control");
                let open=rusqlite::Connection::open_with_flags(f.private.path().join("journal.sqlite"),rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY).expect("independent observer");
                let (release,wait)=std::sync::mpsc::channel();let (started,started_rx)=std::sync::mpsc::channel();
                let block=tokio::task::spawn_blocking(move||{started.send(()).expect("started");wait.recv_timeout(std::time::Duration::from_secs(12)).expect("release blocking worker");});
                started_rx.recv_timeout(std::time::Duration::from_secs(4)).expect("exclusive worker occupied");
                {
                    let effect=j.advance_agent("alice",&f.config.run_id,&f.grant,&model,rx.clone());tokio::pin!(effect);
                    let dispatched=async{
                        loop {
                            let state:String=open.query_row("SELECT state FROM operations WHERE operation_id=?",[op],|r|r.get(0)).expect("observe");
                            if state=="dispatching"{break;}
                            tokio::time::sleep(std::time::Duration::from_millis(5)).await;
                        }
                    };
                    tokio::select!{ _=&mut effect=>panic!("read finished before worker release"),r=tokio::time::timeout(std::time::Duration::from_secs(5),dispatched)=>r.expect("durable barrier") }
                    let held=sender.request(&key("actual-read")).expect("pause after dispatch");assert_eq!(held.state,PauseState::Requested);
                    if !abandon {
                        release.send(()).expect("allow real read");
                        let view=effect.await.expect("read completed");assert_eq!(view.phase,Phase::Paused);
                    }
                }
                if abandon {release.send(()).expect("allow worker cleanup");}
                block.await.expect("blocking slot released");
                tokio::task::spawn_blocking(||()).await.expect("original worker finished");
                assert_eq!(model.calls.load(Ordering::SeqCst),1);
                if abandon {
                    drop(j);let j=f.open();assert_eq!(j.state("alice",op).expect("state").as_deref(),Some("unknown"));
                    assert_eq!(j.agent_view("alice",&f.config.run_id).expect("run").phase,Phase::RecoveryRequired);
                    let held=super::super::pause::receipt(&j.connection,&r,&key("actual-read")).expect("terminal pause");
                    assert_eq!(held.end_reason.as_deref(),Some("recovery_required"));
                }else{
                    assert_eq!(paused(&mut j,&f,&r).expect("ack").state,PauseState::Paused);
                    let text:String=open.query_row("SELECT model_result FROM operations WHERE operation_id=? AND state='succeeded'",[op],|r|r.get(0)).expect("durable result");
                    assert!(text.contains("actual fixture data")||text.contains("allowed data"));
                    assert_eq!(j.agent_view("alice",&f.config.run_id).expect("step count").steps,2);
                }
                assert_eq!(open.query_row("SELECT count(*) FROM events WHERE operation_id=? AND kind='operation.dispatching'",[op],|r|r.get::<_,i64>(0)).expect("dispatch count"),1);
            }
        });
    }
}

fn ordered_start(j: &mut Journal, f: &Fixture, paths: &[&str]) -> Result<Outcome, HostCode> {
    let t = thread("citations");
    create(j, &f.config, &t);
    j.host_request(
        "alice",
        Some(&f.config),
        Some(&f.grant),
        &command(Command::StartQuotedRun {
            target: target(&t, &f.config.run_id),
            instruction: "Quote the requested files.".into(),
            paths: paths.iter().map(|p| (*p).to_owned()).collect(),
        }),
    )
}

#[tokio::test]
async fn ordered_quotation_requires_distinct_approved_reads_and_an_exact_model_response() {
    for repeated_error in [false, true] {
        let f = Fixture::new();
        std::fs::write(f.workspace.path().join("other.txt"), "second code\r\n").expect("test file");
        let mut j = f.open();
        let paths = ["other.txt", "note.txt"];
        ordered_start(&mut j, &f, &paths).expect("explicit quotation");
        ordered_start(&mut j, &f, &paths).expect("same operation");
        assert!(matches!(
            ordered_start(&mut j, &f, &["note.txt", "other.txt"]),
            Err(HostCode::Conflict)
        ));
        let expected = "second code\nallowed data";
        let model = ScriptedModel::new(vec![
            tools(vec![
                call("first", "read_file", json!({"path":"note.txt"})),
                call("second", "read_file", json!({"path":"other.txt"})),
            ]),
            ResponseCandidate {
                text: "<tool_call>read_file</tool_call>".into(),
                ..final_response()
            },
            ResponseCandidate {
                text: if repeated_error {
                    "still wrong"
                } else {
                    expected
                }
                .into(),
                ..final_response()
            },
        ]);
        let (_tx, rx) = watch::channel(false);
        let proposed = f
            .advance(&mut j, &model, rx.clone())
            .await
            .expect("ordered reads");
        assert_eq!(proposed.pending.len(), 2);
        assert!(f.advance(&mut j, &model, rx.clone()).await.is_err());
        for p in proposed.pending {
            j.approve_agent_tool(
                "alice",
                "run-1",
                &p.operation_id,
                f.config.deadline_unix,
                &f.grant,
            )
            .expect("owner approval");
            f.advance(&mut j, &model, rx.clone())
                .await
                .expect("approved read");
        }
        let first = f
            .advance(&mut j, &model, rx.clone())
            .await
            .expect("reject incorrect answer");
        assert_eq!(first.phase, Phase::Ready);
        assert!(first.final_text.is_none());
        drop(j);
        let mut j = f.open();
        let final_view = f
            .advance(&mut j, &model, rx.clone())
            .await
            .expect("bounded correction");
        let proof = command(Command::QuoteProof {
            target: target(&thread("citations"), "run-1"),
        });
        let receipt = j
            .host_request("alice", None, Some(&f.grant), &proof)
            .expect("proof");
        let Outcome::QuoteProof { receipt, .. } = receipt else {
            panic!("quote proof")
        };
        if repeated_error {
            assert_eq!(final_view.phase, Phase::Failed);
            assert_eq!(
                final_view.failure.as_deref(),
                Some("ordered_quotation_mismatch")
            );
            assert!(receipt.is_none() && final_view.final_text.is_none());
        } else {
            assert_eq!(final_view.phase, Phase::Completed);
            assert_eq!(final_view.final_text.as_deref(), Some(expected));
            assert_eq!(receipt.expect("durable receipt").source_count, 2);
            assert!(
                j.agent_view("alice", "run-1")
                    .expect("metadata")
                    .final_text
                    .is_none()
            );
            std::fs::write(f.workspace.path().join("note.txt"), "replaced")
                .expect("change actual source");
            assert!(
                j.agent_view_authorized("alice", "run-1", &f.grant)
                    .await
                    .is_err()
            );
        }
        assert!(j.host_request("bob", None, Some(&f.grant), &proof).is_err());
        f.grant.request_revoke();
        assert!(
            j.host_request("alice", None, Some(&f.grant), &proof)
                .is_err()
        );
        let requests = model.requests.lock().expect("requests");
        assert_eq!(requests.len(), 3);
        assert_eq!(
            requests[0]
                .tools
                .iter()
                .map(|t| t.name.as_str())
                .collect::<Vec<_>>(),
            ["read_file"]
        );
        assert_eq!(
            requests[0].tools[0].parameters,
            json!({"type":"object","properties":{"path":{"type":"string","enum":paths}},
                   "required":["path"],"additionalProperties":false})
        );
        for req in &requests[1..] {
            assert!(req.tools.is_empty());
            assert!(
                req.messages
                    .iter()
                    .filter(|m| m.role != Role::Tool)
                    .all(|m| !m.content.contains("second code")
                        && !m.content.contains("allowed data"))
            );
        }
    }
}

#[tokio::test]
async fn ordered_quotation_rejects_extra_fields_before_any_intent_is_saved() {
    for rejected in [
        json!({"path":"other.txt","start_line":1,"end_line":2}),
        json!({"path":"other.txt","start_byte":0}),
        json!({"path":"other.txt","unknown":false}),
        json!({"path":"outside.txt"}),
    ] {
        let f = Fixture::new();
        let mut j = f.open();
        ordered_start(&mut j, &f, &["note.txt", "other.txt"]).expect("selected paths");
        let model = ScriptedModel::new(vec![tools(vec![
            call("valid", "read_file", json!({"path":"note.txt"})),
            call("rejected", "read_file", rejected),
        ])]);
        let (_tx, rx) = watch::channel(false);
        assert!(f.advance(&mut j, &model, rx).await.is_err());
        let counts: (i64,i64,i64) = j.connection.query_row(
            "SELECT (SELECT count(*) FROM operations),(SELECT count(*) FROM approvals),(SELECT count(*) FROM responses)",
            [], |r| Ok((r.get(0)?,r.get(1)?,r.get(2)?))
        ).expect("uncommitted proposal");
        assert_eq!(counts, (0, 0, 0));
    }
}

#[tokio::test]
async fn ordered_quotation_refuses_unselected_duplicate_or_missing_sources() {
    for (paths, proposals) in [
        (vec!["../bad"], vec![]),
        (vec!["note.txt", "note.txt"], vec![]),
        (vec!["note.txt"], vec!["outside.txt"]),
        (vec!["note.txt"], vec!["note.txt", "note.txt"]),
        (vec!["note.txt"], vec![]),
    ] {
        let f = Fixture::new();
        let mut j = f.open();
        if ordered_start(&mut j, &f, &paths).is_err() {
            assert!(paths.len() == 2 || paths[0] == "../bad");
            continue;
        }
        let candidate = if proposals.is_empty() {
            final_response()
        } else {
            tools(
                proposals
                    .iter()
                    .enumerate()
                    .map(|(i, path)| call(&format!("read-{i}"), "read_file", json!({"path":path})))
                    .collect(),
            )
        };
        let model = ScriptedModel::new(vec![candidate]);
        let (_tx, rx) = watch::channel(false);
        let view = f.advance(&mut j, &model, rx).await;
        if proposals.is_empty() {
            assert_eq!(view.expect("no evidence, no answer").phase, Phase::Failed);
        } else {
            assert!(view.is_err());
        }
        let op: i64 = j
            .connection
            .query_row("SELECT count(*) FROM operations", [], |r| r.get(0))
            .expect("effects");
        assert_eq!(op, 0);
    }
}

#[tokio::test]
async fn model_route_binding_survives_reopen_and_rejects_substitution_before_dispatch() {
    use orange_protocol::model_capabilities::ModelProtocol;
    use orange_protocol::provider_route::{ModelEndpoint, ProviderRoute, RoutingPolicy};
    let f = Fixture::new();
    let mut j = f.open();
    let t = thread("routes");
    create(&mut j, &f.config, &t);
    let target = target(&t, "run-1");
    let route = ProviderRoute {
        schema_version: 1,
        policy: RoutingPolicy::LocalOnly,
        model_version: f.config.model_version.clone(),
        protocol: ModelProtocol::Responses,
        capability_sha256: "a".repeat(64),
        endpoint: ModelEndpoint::LocalModelHost {
            connection_id: format!("local-{}", "b".repeat(64)),
            endpoint_sha256: "c".repeat(64),
            credential_scope_sha256: "d".repeat(64),
        },
    };
    let start = |route| {
        command(Command::StartRoutedRun {
            target: target.clone(),
            instruction: "Answer locally.".into(),
            route,
        })
    };
    j.host_request(
        "alice",
        Some(&f.config),
        Some(&f.grant),
        &start(route.clone()),
    )
    .expect("pinned local run");
    let mut other = route.clone();
    other.protocol = ModelProtocol::ChatCompletions;
    assert!(matches!(
        j.host_request(
            "alice",
            Some(&f.config),
            Some(&f.grant),
            &start(other.clone())
        ),
        Err(HostCode::Conflict)
    ));
    drop(j);
    let mut j = f.open();
    assert_eq!(
        j.model_route("alice", "run-1").expect("read routing"),
        Some(route.clone())
    );
    assert!(j.model_route("bob", "run-1").is_err());
    struct Bound {
        observed: ProviderRoute,
        inner: ScriptedModel,
    }
    impl ModelGateway for Bound {
        fn observed_route(&self) -> Option<&ProviderRoute> {
            Some(&self.observed)
        }
        fn generate<'a>(
            &'a self,
            r: &'a GenerateRequest,
            c: watch::Receiver<bool>,
        ) -> ModelFuture<'a> {
            self.inner.generate(r, c)
        }
    }
    let (_s, rx) = watch::channel(false);
    let mut gateway = Bound {
        observed: other,
        inner: ScriptedModel::new(vec![final_response()]),
    };
    assert!(
        j.advance_agent("alice", "run-1", &f.grant, &gateway, rx.clone())
            .await
            .is_err()
    );
    gateway.observed = route.clone();
    if let ModelEndpoint::LocalModelHost {
        credential_scope_sha256,
        ..
    } = &mut gateway.observed.endpoint
    {
        *credential_scope_sha256 = "0".repeat(64);
    }
    assert!(
        j.advance_agent("alice", "run-1", &f.grant, &gateway, rx.clone())
            .await
            .is_err()
    );
    assert!(
        j.advance_agent("alice", "run-1", &f.grant, &gateway.inner, rx.clone())
            .await
            .is_err()
    );
    assert_eq!(gateway.inner.calls.load(Ordering::SeqCst), 0);
    assert_eq!(
        j.agent_view("alice", "run-1").expect("facts").invocations,
        0
    );
    gateway.observed = route;
    assert_eq!(
        j.advance_agent("alice", "run-1", &f.grant, &gateway, rx)
            .await
            .expect("matched actual route")
            .phase,
        Phase::Completed
    );
}

#[tokio::test]
async fn auxiliary_work_reserves_the_original_budget_and_missing_usage_is_not_synthesized() {
    use orange_protocol::{
        agent_host::DerivedPurpose,
        model_capabilities::ModelProtocol,
        provider_route::{ModelEndpoint, ProviderRoute, RoutingPolicy},
    };
    let mut f = Fixture::new();
    f.config.max_invocations = 2;
    let mut j = f.open();
    let t = thread("aux");
    let root = target(&t, &f.config.run_id);
    create(&mut j, &f.config, &t);
    let pinned = ProviderRoute {
        schema_version: 1,
        policy: RoutingPolicy::LocalOnly,
        model_version: f.config.model_version.clone(),
        capability_sha256: "a".repeat(64),
        protocol: ModelProtocol::Responses,
        endpoint: ModelEndpoint::LocalModelHost {
            connection_id: format!("local-{}", "b".repeat(64)),
            endpoint_sha256: "c".repeat(64),
            credential_scope_sha256: "d".repeat(64),
        },
    };
    struct Bound(ProviderRoute, ScriptedModel);
    impl ModelGateway for Bound {
        fn observed_route(&self) -> Option<&ProviderRoute> {
            Some(&self.0)
        }
        fn generate<'a>(
            &'a self,
            r: &'a GenerateRequest,
            c: watch::Receiver<bool>,
        ) -> ModelFuture<'a> {
            self.1.generate(r, c)
        }
    }
    let model = Bound(
        pinned.clone(),
        ScriptedModel::new(vec![final_response(), final_response()]),
    );
    j.host_request(
        "alice",
        Some(&f.config),
        Some(&f.grant),
        &command(Command::StartRoutedRun {
            target: root,
            instruction: "answer".into(),
            route: pinned,
        }),
    )
    .expect("owned Run");
    let (_tx, rx) = watch::channel(false);
    j.advance_agent("alice", "run-1", &f.grant, &model, rx.clone())
        .await
        .expect("parent completed");
    let point = j
        .save_checkpoint("alice", "run-1", "done", None)
        .expect("terminal parent");
    let origin = ForkOrigin {
        schema_version: 1,
        parent_run: "run-1".into(),
        source: (&point).into(),
        expected_head: (&point).into(),
    };
    let config = RunConfig {
        run_id: "title".into(),
        max_steps: 1,
        max_invocations: 1,
        ..f.config.clone()
    };
    j.derive_local_answer(&config, &origin, DerivedPurpose::Title, &f.grant)
        .await
        .expect("reserve one call");
    drop(j);
    let mut j = f.open();
    j.derive_local_answer(&config, &origin, DerivedPurpose::Title, &f.grant)
        .await
        .expect("same allocation after restart");
    assert!(
        j.derive_local_answer(&config, &origin, DerivedPurpose::Memory, &f.grant)
            .await
            .is_err()
    );
    let other = RunConfig {
        run_id: "second".into(),
        ..config.clone()
    };
    assert!(
        j.derive_local_answer(&other, &origin, DerivedPurpose::Summary, &f.grant)
            .await
            .is_err()
    );
    assert_eq!(
        j.fork_family("alice", "run-1")
            .expect("root limits")
            .remaining_invocations,
        0
    );
    let child = target(&t, "title");
    let denied = j.host_request(
        "alice",
        None,
        Some(&f.grant),
        &command(Command::QueueInput {
            target: child.clone(),
            input_id: "extra".to_string().try_into().expect("id"),
            text: "switch task".into(),
        }),
    );
    assert!(matches!(denied, Err(HostCode::UnsupportedAction)));
    assert_eq!(
        j.advance_agent("alice", "title", &f.grant, &model, rx)
            .await
            .expect("one derived call")
            .phase,
        Phase::Completed
    );
    let inv: String = j
        .connection
        .query_row(
            "SELECT invocation FROM runtime_invocations WHERE run_id='title'",
            [],
            |r| r.get(0),
        )
        .expect("durable id");
    let receipt = attribution::read(&j.connection, "alice", "title", &inv).expect("native trace");
    assert_eq!(receipt.root_run, "run-1");
    assert!(receipt.usage.is_none() && receipt.price_version.is_none());
    assert_eq!(receipt.purpose, orange_protocol::InvocationPurpose::Title);
    assert!(attribution::read(&j.connection, "alice", "run-1", &inv).is_err());
    assert!(attribution::read(&j.connection, "bob", "title", &inv).is_err());
    assert!(
        j.agent_view("alice", "title")
            .expect("metadata")
            .final_text
            .is_none()
    );
    j.cancel_agent_run("alice", "run-1").expect("revoke parent");
    assert!(attribution::read(&j.connection, "alice", "title", &inv).is_err());
    assert!(
        j.agent_view_authorized("alice", "title", &f.grant)
            .await
            .expect("revoked terminal")
            .final_text
            .is_none()
    );
}
