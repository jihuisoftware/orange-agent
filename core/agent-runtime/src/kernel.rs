//! Trusted entry point shared by local transports. Authority comes from the host session.
use crate::{Journal, checkpoints::CheckpointReader, engine::RunConfig, workspace::WorkspaceGrant};
use orange_protocol::agent_host::{HostCode, HostRequest, Outcome};

#[derive(Clone, Copy)]
pub struct HostContext<'a> {
    pub owner: &'a str,
    pub workspace: Option<&'a WorkspaceGrant>,
    /// Only the authenticated host can construct the configuration used to start a Run.
    pub new_run: Option<&'a RunConfig>,
}

pub type KernelResult = Result<Outcome, HostCode>;

/// Implementations use the authenticated context for every request, including retries.
pub trait AgentKernel {
    fn execute(&mut self, context: HostContext<'_>, request: &HostRequest) -> KernelResult;
}

impl AgentKernel for Journal {
    fn execute(&mut self, context: HostContext<'_>, request: &HostRequest) -> KernelResult {
        self.host_request(context.owner, context.new_run, context.workspace, request)
    }
}

impl AgentKernel for CheckpointReader {
    fn execute(&mut self, context: HostContext<'_>, request: &HostRequest) -> KernelResult {
        request.validate()?;
        if !request.command.is_read_only() {
            return Err(HostCode::UnsupportedAction);
        }
        let grant = context.workspace.ok_or(HostCode::Forbidden)?;
        self.read_host_request(context.owner, grant, request)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use orange_protocol::agent_host::{Command, ThreadId};
    use std::collections::VecDeque;

    // A transport harness can replay a fixed trace without loading a model or opening storage.
    // Unscripted inputs leave the next expected entry in place.
    struct ScriptedKernel {
        expected: VecDeque<(&'static str, ThreadId)>,
    }
    impl AgentKernel for ScriptedKernel {
        fn execute(&mut self, context: HostContext<'_>, request: &HostRequest) -> KernelResult {
            request.validate()?;
            let (owner, expected) = self.expected.front().ok_or(HostCode::Conflict)?;
            if *owner != context.owner {
                return Err(HostCode::Forbidden);
            }
            match &request.command {
                Command::CreateThread { thread_id } if thread_id == expected => {
                    self.expected.pop_front();
                    Ok(Outcome::ThreadCreated {
                        thread_id: thread_id.clone(),
                    })
                }
                _ => Err(HostCode::Conflict),
            }
        }
    }

    fn submit(kernel: &mut dyn AgentKernel, owner: &str, bytes: &[u8]) -> KernelResult {
        let request = HostRequest::decode(bytes)?;
        kernel.execute(
            HostContext {
                owner,
                workspace: None,
                new_run: None,
            },
            &request,
        )
    }

    #[test]
    fn transport_replay_refuses_unexpected_order_owner_version_and_extra_calls() {
        let first = br#"{"schema_version":1,"command":{"type":"create_thread","thread_id":"thread:first"}}"#;
        let second = br#"{"schema_version":1,"command":{"type":"create_thread","thread_id":"thread:second"}}"#;
        let mut kernel = ScriptedKernel {
            expected: ["thread:first", "thread:second"]
                .map(|id| {
                    (
                        "alice",
                        ThreadId::try_from(id.to_owned()).expect("explicit thread"),
                    )
                })
                .into(),
        };
        assert_eq!(
            submit(&mut kernel, "alice", second).expect_err("wrong order"),
            HostCode::Conflict
        );
        assert_eq!(
            submit(&mut kernel, "bob", first).expect_err("wrong owner"),
            HostCode::Forbidden
        );
        assert_eq!(
            submit(&mut kernel, "alice", br#"{"schema_version":2}"#).expect_err("unsupported"),
            HostCode::UnsupportedVersion
        );
        for bytes in [first.as_slice(), second] {
            assert!(matches!(
                submit(&mut kernel, "alice", bytes),
                Ok(Outcome::ThreadCreated { .. })
            ));
        }
        assert_eq!(
            submit(&mut kernel, "alice", second).expect_err("script exhausted"),
            HostCode::Conflict
        );
    }
}
