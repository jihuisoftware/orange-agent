//! The input counter is read-only. Budget consent comes after its success.
//! No branch returns to preparation once the generation is submitted.
use super::super::{
    Result, desk,
    wire::{Cause, ModelFault, Phase},
};
use orange_model_runtime::{
    GenerateRequest, ModelError, ResponseCandidate,
    llama::{GenerationFailure, GenerationStage, LlamaClient},
    supervisor::ProcessError,
};
use std::time::Duration;
use tokio::time::{Instant, timeout_at};

pub(super) fn artifact() -> ModelFault {
    ModelFault {
        phase: Phase::Startup,
        cause: Cause::Artifact,
        status: None,
        checks: 0,
    }
}
pub(super) fn cleanup() -> ModelFault {
    ModelFault {
        phase: Phase::Cleanup,
        cause: Cause::Unknown,
        status: None,
        checks: 0,
    }
}
pub(super) fn startup(e: ProcessError) -> ModelFault {
    let cause = match e {
        ProcessError::Invalid | ProcessError::Integrity => Cause::Artifact,
        ProcessError::Busy => Cause::Busy,
        ProcessError::RecoveryRequired | ProcessError::CleanupUnknown => return cleanup(),
        ProcessError::Cancelled => Cause::Cancelled,
        ProcessError::Startup | ProcessError::Io(_) => Cause::Unavailable,
    };
    ModelFault {
        phase: Phase::Startup,
        cause,
        status: None,
        checks: 0,
    }
}
fn classify(err: GenerationFailure, checks: u8) -> ModelFault {
    let phase = match err.stage {
        GenerationStage::Input => Phase::Input,
        GenerationStage::Submission => Phase::Submission,
        GenerationStage::Stream => Phase::Stream,
        GenerationStage::Completion => Phase::Completion,
    };
    let cause = match err.cause {
        ModelError::Limit if phase == Phase::Input => Cause::Context,
        ModelError::Limit | ModelError::Protocol => Cause::Protocol,
        ModelError::RateLimited => Cause::Busy,
        ModelError::Invalid => Cause::Rejected,
        ModelError::Incomplete | ModelError::OutputTruncated => Cause::Incomplete,
        ModelError::Cancelled => Cause::Cancelled,
        ModelError::Unavailable if err.status.is_some_and(|v| (400..500).contains(&v)) => {
            Cause::Rejected
        }
        ModelError::Unavailable => Cause::Unavailable,
    };
    ModelFault {
        phase,
        cause,
        status: err.status,
        checks,
    }
}
pub(super) async fn generate(
    client: &LlamaClient,
    request: &GenerateRequest,
    admit: impl FnOnce() -> Result<()>,
) -> Result<ResponseCandidate> {
    let started = Instant::now();
    let mut checks = 0;
    let prepared = loop {
        desk::guard()?;
        checks += 1;
        let input_deadline = started + Duration::from_secs(12);
        match timeout_at(input_deadline, client.prepare(request)).await {
            Ok(Ok(p)) => break p,
            Ok(Err(e)) if checks == 1 && e.transient_input() => {
                let fault = classify(e, checks);
                eprintln!(
                    "retry_read_only_input cause={:?} http={:?}",
                    fault.cause, fault.status
                );
                tokio::time::sleep(Duration::from_millis(125)).await;
            }
            Ok(Err(e)) => return Err(classify(e, checks).into()),
            Err(_) => {
                return Err(ModelFault {
                    phase: Phase::Input,
                    cause: Cause::Timeout,
                    status: None,
                    checks,
                }
                .into());
            }
        }
    };
    desk::guard()?;
    admit()?;
    let (_keep, rx) = tokio::sync::watch::channel(false);
    let answer = timeout_at(started + Duration::from_secs(60), prepared.submit(rx))
        .await
        .map_err(|_| ModelFault {
            phase: Phase::Submission,
            cause: Cause::Timeout,
            status: None,
            checks,
        })?
        .map_err(|e| classify(e, checks))?;
    if answer.finish_reason != "stop" || !answer.tool_calls.is_empty() {
        return Err(ModelFault {
            phase: Phase::Completion,
            cause: Cause::Incomplete,
            status: None,
            checks,
        }
        .into());
    }
    Ok(answer)
}

#[cfg(test)]
mod tests {
    use super::*;
    use orange_model_runtime::{Message, Role};
    use std::{
        cell::Cell,
        io::{Read, Write},
        os::unix::{fs::PermissionsExt, net::UnixListener},
    };

    // Private failure-only transport. The client still performs actual
    // serialization, HTTP validation, preflight and the approval barrier.
    fn scenario(
        statuses: &[u16],
        approve: bool,
        expected: Option<Phase>,
        counts: (usize, usize, usize),
    ) {
        let root = tempfile::tempdir_in("/private/tmp").expect("private directory");
        std::fs::set_permissions(root.path(), std::fs::Permissions::from_mode(0o700))
            .expect("permissions");
        let path = root.path().join("probe");
        let listener = UnixListener::bind(&path).expect("socket");
        listener.set_nonblocking(true).expect("nonblocking");
        let statuses = statuses.to_vec();
        let (stop, rx) = std::sync::mpsc::channel();
        let server = std::thread::spawn(move || {
            let (mut checks, mut submits) = (0, 0);
            while rx.try_recv().is_err() {
                let Ok((mut stream, _)) = listener.accept() else {
                    std::thread::sleep(Duration::from_millis(2));
                    continue;
                };
                stream.set_nonblocking(false).expect("blocking");
                stream
                    .set_read_timeout(Some(Duration::from_secs(2)))
                    .expect("timeout");
                let mut raw = Vec::new();
                loop {
                    let mut buf = [0; 2048];
                    let n = stream.read(&mut buf).expect("request");
                    assert!(n > 0 && raw.len() < 8192);
                    raw.extend_from_slice(&buf[..n]);
                    let Some(end) = raw.windows(4).position(|b| b == b"\r\n\r\n") else {
                        continue;
                    };
                    let headers = String::from_utf8_lossy(&raw[..end]).to_ascii_lowercase();
                    let len: usize = headers
                        .lines()
                        .find_map(|s| s.strip_prefix("content-length: "))
                        .expect("length")
                        .parse()
                        .expect("integer");
                    if raw.len() >= end + 4 + len {
                        break;
                    }
                }
                let status = statuses[checks + submits];
                let body = if raw.starts_with(b"POST /v1/chat/completions/input_tokens ") {
                    checks += 1;
                    r#"{"input_tokens":12}"#
                } else {
                    assert!(raw.starts_with(b"POST /v1/chat/completions "));
                    submits += 1;
                    "data: {\"id\":\"reply\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"private\"},\"finish_reason\":null}]}\n\n"
                };
                let _ = write!(
                    stream,
                    "HTTP/1.1 {status} reply\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()
                );
            }
            (checks, submits)
        });
        let client = LlamaClient::private_socket(&path, "s".repeat(32), "test-only".into(), 512)
            .expect("local");
        let q = GenerateRequest {
            invocation_id: "unit".into(),
            model_version: "test-only".into(),
            messages: vec![Message::plain(Role::User, "secret".into())],
            tools: vec![],
            max_output_tokens: 64,
        };
        let gate = Cell::new(0);
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .expect("runtime");
        let err = runtime
            .block_on(generate(&client, &q, || {
                gate.set(gate.get() + 1);
                if approve {
                    Ok(())
                } else {
                    Err("authorization withdrawn".into())
                }
            }))
            .expect_err("not a complete result");
        stop.send(()).expect("stop");
        let (pre, posted) = server.join().expect("fixture");
        assert_eq!((pre, gate.get(), posted), counts);
        let diagnostic = err.downcast_ref::<ModelFault>();
        assert_eq!(diagnostic.map(|fault| fault.phase), expected);
        if let Some(f) = diagnostic {
            assert!(f.valid());
            assert_eq!(usize::from(f.checks), pre);
            assert!(!f.to_string().contains("private") && !f.to_string().contains("secret"));
        }
    }
    #[test]
    fn input_retry_is_bounded_and_only_before_permission() {
        scenario(&[503, 503], true, Some(Phase::Input), (2, 0, 0));
        scenario(&[403], true, Some(Phase::Input), (1, 0, 0));
        scenario(&[429], true, Some(Phase::Input), (1, 0, 0));
        scenario(&[503, 200], false, None, (2, 1, 0));
    }
    #[test]
    fn generation_failure_never_reenters_the_budget_gate() {
        scenario(&[503, 200, 503], true, Some(Phase::Submission), (2, 1, 1));
        scenario(&[200, 200], true, Some(Phase::Completion), (1, 1, 1));
    }
}

#[cfg(test)]
#[test]
#[ignore = "requires the pinned 0.5B coder and CPU executable"]
fn owned_backend_exit_before_and_after_admission() {
    use super::Model;
    use rustix::process::{Pid, Signal, kill_process};
    let fixture = tempfile::tempdir_in("/private/tmp").expect("own project");
    let q = GenerateRequest {
        invocation_id: "admission-check".into(),
        model_version: super::ALIAS.into(),
        messages: vec![orange_protocol::model::Message::plain(
            orange_protocol::model::Role::User,
            "Give one word for orange.".into(),
        )],
        tools: vec![],
        max_output_tokens: 64,
    };
    for before in [true, false] {
        let mut model = Model::start(fixture.path()).expect("pinned backend");
        // Only a child launched by this test, held live and not yet reaped.
        // No PID file, process enumeration or external target is used.
        let pid = Pid::from_raw(model.engine.record().pid.expect("child") as i32).expect("pid");
        let client = model.engine.client().expect("ready");
        let stop = || {
            kill_process(pid, Signal::KILL).expect("terminate this test's own child");
            std::thread::sleep(Duration::from_millis(180));
        };
        if before {
            stop();
        }
        let mut permits = 0;
        let result = model.runtime.block_on(generate(client, &q, || {
            permits += 1;
            if !before {
                stop();
            }
            Ok(())
        }));
        let problem = result.expect_err("backend must be gone");
        let f = problem.downcast_ref::<ModelFault>().expect("typed fault");
        assert_eq!(f.cause, Cause::Unavailable);
        assert_eq!(
            (f.phase, f.checks, permits),
            if before {
                (Phase::Input, 2, 0)
            } else {
                (Phase::Submission, 1, 1)
            }
        );
        model.stop().expect("reap backend");
        assert_eq!(model.engine.record().phase, "stopped");
        eprintln!(
            "REAL_EXIT phase={:?} checks={} permits={permits} stopped=true",
            f.phase, f.checks
        );
    }
    let mut recovered = Model::start(fixture.path()).expect("new model");
    let answer = recovered
        .runtime
        .block_on(generate(
            recovered.engine.client().expect("ready"),
            &q,
            || Ok(()),
        ))
        .expect("fresh run");
    assert!(!answer.text.trim().is_empty());
    recovered.stop().expect("reap fresh child");
    eprintln!("REAL_EXIT fresh=true final=true stopped=true");
}
