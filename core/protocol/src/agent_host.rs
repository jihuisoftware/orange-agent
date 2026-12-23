//! Privileged local Host wire protocol. The authenticated owner is supplied by the transport.
use crate::{events::parse_cursor, request_digest, valid_digest, valid_id};
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum HostCode {
    InvalidRequest,
    UnsupportedVersion,
    InvalidCursor,
    Forbidden,
    NotFound,
    Conflict,
    ApprovalRequired,
    RecoveryRequired,
    UnsupportedAction,
    StorageUnavailable,
    Busy,
    QueueFull,
    RunClosed,
}
impl std::fmt::Display for HostCode {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}
impl std::error::Error for HostCode {}
fn thread_id(s: &str) -> bool {
    s.strip_prefix("thread:")
        .or_else(|| s.strip_prefix("legacy:"))
        .is_some_and(valid_id)
}
fn step_id(s: &str) -> bool {
    s.strip_prefix("step-").is_some_and(valid_digest)
}
macro_rules! id {
    ($name:ident,$validate:ident) => {
        #[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
        #[serde(try_from = "String", into = "String")]
        pub struct $name(String);
        impl TryFrom<String> for $name {
            type Error = HostCode;
            fn try_from(v: String) -> Result<Self, Self::Error> {
                if $validate(&v) {
                    Ok(Self(v))
                } else {
                    Err(HostCode::InvalidRequest)
                }
            }
        }
        impl From<$name> for String {
            fn from(v: $name) -> String {
                v.0
            }
        }
        impl $name {
            pub fn as_str(&self) -> &str {
                &self.0
            }
        }
    };
}
id!(ThreadId, thread_id);
id!(RunId, valid_id);
id!(InputId, valid_id);
id!(PauseId, valid_id);
id!(ToolViewChangeId, valid_id);
id!(StepId, step_id);
id!(InvocationId, valid_id);
id!(OperationId, valid_id);

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RunRef {
    pub thread_id: ThreadId,
    pub run_id: RunId,
}
impl RunRef {
    pub fn legacy(run: RunId) -> Self {
        Self {
            thread_id: ThreadId(format!("legacy:{}", run.as_str())),
            run_id: run,
        }
    }
    pub fn model_step(&self, owner: &str, invocation: &InvocationId) -> Result<StepId, HostCode> {
        let hash = request_digest("agent.host.model-step.v1", &(owner, self, invocation))
            .map_err(|_| HostCode::InvalidRequest)?;
        Ok(StepId(format!("step-{hash}")))
    }
    pub fn operation_step(
        &self,
        owner: &str,
        invocation: &InvocationId,
        operation: &OperationId,
    ) -> Result<StepId, HostCode> {
        let hash = request_digest(
            "agent.host.operation-step.v1",
            &(owner, self, invocation, operation),
        )
        .map_err(|_| HostCode::InvalidRequest)?;
        Ok(StepId(format!("step-{hash}")))
    }
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EventCursor {
    pub target: RunRef,
    pub after: String,
    pub through: Option<String>,
}
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ApprovalBinding {
    pub target: RunRef,
    pub step_id: StepId,
    pub invocation_id: InvocationId,
    pub operation_id: OperationId,
    pub tool_name: String,
    pub tool_version: String,
    pub argument_sha256: String,
    pub tool_execution_sha256: String,
    pub environment: String,
    pub policy_id: String,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReadTool {
    ListDirectory,
    ReadFile,
    SearchFiles,
    SearchText,
}
impl ReadTool {
    pub const ALL: [Self; 4] = [
        Self::ListDirectory,
        Self::ReadFile,
        Self::SearchFiles,
        Self::SearchText,
    ];
    pub fn name(self) -> &'static str {
        match self {
            Self::ListDirectory => "list_directory",
            Self::ReadFile => "read_file",
            Self::SearchFiles => "search_files",
            Self::SearchText => "search_text",
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case", deny_unknown_fields)]
pub enum Command {
    CreateThread {
        thread_id: ThreadId,
    },
    StartRun {
        target: RunRef,
        instruction: String,
    },
    StartRoutedRun {
        target: RunRef,
        instruction: String,
        route: crate::provider_route::ProviderRoute,
    },
    StartQuotedRun {
        target: RunRef,
        instruction: String,
        paths: Vec<String>,
    },
    PauseRun {
        target: RunRef,
        pause_id: PauseId,
    },
    ActivePause {
        target: RunRef,
    },
    PauseStatus {
        target: RunRef,
        pause_id: PauseId,
    },
    ResumeRun {
        target: RunRef,
        pause_id: PauseId,
    },
    ReadToolView {
        target: RunRef,
    },
    SelectToolView {
        target: RunRef,
        change_id: ToolViewChangeId,
        expected_revision: String,
        tools: Vec<ReadTool>,
    },
    InvocationToolView {
        target: RunRef,
        invocation_id: InvocationId,
    },
    QueueInput {
        target: RunRef,
        input_id: InputId,
        text: String,
    },
    InputHistory {
        target: RunRef,
        cursor: Option<InputHistoryCursor>,
        limit: u16,
    },
    InputStatus {
        target: RunRef,
        input_id: InputId,
    },
    RunControl {
        target: RunRef,
    },
    LocateRun {
        run_id: RunId,
    },
    InvocationAttribution {
        target: RunRef,
        invocation_id: InvocationId,
    },
    ModelRoute {
        target: RunRef,
    },
    QuoteProof {
        target: RunRef,
    },
    Status {
        target: RunRef,
    },
    Reconnect {
        target: RunRef,
        cursor: Option<EventCursor>,
        limit: u16,
    },
    ReviewTool {
        target: RunRef,
        operation_id: OperationId,
    },
    ApproveTool {
        binding: ApprovalBinding,
        expires_unix: String,
    },
    CancelRun {
        target: RunRef,
    },
}
impl Command {
    pub fn is_read_only(&self) -> bool {
        match self {
            Self::ActivePause { .. }
            | Self::PauseStatus { .. }
            | Self::ReadToolView { .. }
            | Self::InvocationToolView { .. }
            | Self::InputHistory { .. }
            | Self::InputStatus { .. }
            | Self::RunControl { .. }
            | Self::LocateRun { .. }
            | Self::InvocationAttribution { .. }
            | Self::ModelRoute { .. }
            | Self::QuoteProof { .. }
            | Self::Status { .. }
            | Self::Reconnect { .. }
            | Self::ReviewTool { .. } => true,
            Self::PauseRun { .. }
            | Self::ResumeRun { .. }
            | Self::SelectToolView { .. }
            | Self::QueueInput { .. }
            | Self::CreateThread { .. }
            | Self::StartRun { .. }
            | Self::StartRoutedRun { .. }
            | Self::StartQuotedRun { .. }
            | Self::ApproveTool { .. }
            | Self::CancelRun { .. } => false,
        }
    }
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct HostRequest {
    pub schema_version: u16,
    pub command: Command,
}
impl HostRequest {
    pub fn decode(bytes: &[u8]) -> Result<Self, HostCode> {
        #[derive(Deserialize)]
        struct Header {
            schema_version: u16,
        }
        if bytes.len() > 65536 {
            return Err(HostCode::InvalidRequest);
        }
        let header: Header = serde_json::from_slice(bytes).map_err(|_| HostCode::InvalidRequest)?;
        if header.schema_version != 1 {
            return Err(HostCode::UnsupportedVersion);
        }
        let req: Self = serde_json::from_slice(bytes).map_err(|_| HostCode::InvalidRequest)?;
        req.validate()?;
        Ok(req)
    }
    pub fn validate(&self) -> Result<(), HostCode> {
        if self.schema_version != 1 {
            return Err(HostCode::UnsupportedVersion);
        }
        match &self.command {
            Command::SelectToolView {
                target,
                expected_revision,
                tools,
                ..
            } => {
                if !target.thread_id.as_str().starts_with("thread:")
                    || parse_cursor(expected_revision).is_none()
                    || tools.len() > 4
                    || tools
                        .iter()
                        .collect::<std::collections::BTreeSet<_>>()
                        .len()
                        != tools.len()
                {
                    return Err(HostCode::InvalidRequest);
                }
                Ok(())
            }
            Command::InputHistory {
                target,
                cursor,
                limit,
            } => {
                if !(1..=32).contains(limit) {
                    return Err(HostCode::InvalidRequest);
                }
                if cursor.as_ref().is_some_and(|c| &c.target != target) {
                    return Err(HostCode::InvalidCursor);
                }
                Ok(())
            }
            Command::QueueInput { target, text, .. }
                if !target.thread_id.as_str().starts_with("thread:")
                    || text.trim().is_empty()
                    || text.len() > 8192 =>
            {
                Err(HostCode::InvalidRequest)
            }
            Command::CreateThread { thread_id } if !thread_id.as_str().starts_with("thread:") => {
                Err(HostCode::InvalidRequest)
            }
            Command::StartQuotedRun { paths, .. }
                if !(1..=4).contains(&paths.len())
                    || paths
                        .iter()
                        .any(|path| path.is_empty() || path.len() > 4096)
                    || paths
                        .iter()
                        .collect::<std::collections::BTreeSet<_>>()
                        .len()
                        != paths.len() =>
            {
                Err(HostCode::InvalidRequest)
            }
            Command::StartRun {
                target,
                instruction,
            }
            | Command::StartRoutedRun {
                target,
                instruction,
                ..
            }
            | Command::StartQuotedRun {
                target,
                instruction,
                ..
            } if !target.thread_id.as_str().starts_with("thread:")
                || instruction.trim().is_empty()
                || instruction.len() > 32768 =>
            {
                Err(HostCode::InvalidRequest)
            }
            Command::Reconnect {
                target,
                cursor,
                limit,
            } => {
                if !(1..=100).contains(limit) {
                    return Err(HostCode::InvalidRequest);
                }
                if let Some(c) = cursor {
                    let after = parse_cursor(&c.after).ok_or(HostCode::InvalidCursor)?;
                    if c.target != *target
                        || c.through
                            .as_ref()
                            .is_some_and(|v| parse_cursor(v).is_none_or(|n| n < after))
                    {
                        return Err(HostCode::InvalidCursor);
                    }
                }
                Ok(())
            }
            Command::ApproveTool {
                binding,
                expires_unix,
            } if !(valid_id(&binding.tool_name)
                && valid_id(&binding.tool_version)
                && valid_digest(&binding.argument_sha256)
                && valid_digest(&binding.tool_execution_sha256)
                && valid_id(&binding.environment)
                && valid_id(&binding.policy_id)
                && parse_cursor(expires_unix).is_some_and(|v| v > 0)) =>
            {
                Err(HostCode::InvalidRequest)
            }
            _ => Ok(()),
        }
    }
}
#[derive(Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum EventClass {
    Run,
    Model,
    Operation,
    Unrecognized,
}
#[derive(Debug, Serialize)]
pub struct HostEvent {
    pub seq: String,
    pub event_name: String,
    pub class: EventClass,
    pub step_id: Option<StepId>,
    pub invocation_id: Option<InvocationId>,
    pub operation_id: Option<OperationId>,
}
#[derive(Debug, Serialize)]
pub struct EventPage {
    pub target: RunRef,
    pub events: Vec<HostEvent>,
    pub next_page: Option<EventCursor>,
    pub resume: EventCursor,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "snake_case")]
pub enum HostPhase {
    PausePending,
    Paused,
    Ready,
    ModelPending,
    ToolsPending,
    AwaitingUser,
    Completed,
    Cancelled,
    Limited,
    Failed,
    RecoveryRequired,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InputState {
    Queued,
    Applied,
    Discarded,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InputHistoryCursor {
    pub target: RunRef,
    pub before: InputId,
}
#[derive(Debug, Serialize)]
pub struct InputHistoryPage {
    pub target: RunRef,
    pub receipts: Vec<InputReceipt>,
    pub next: Option<InputHistoryCursor>,
}
#[derive(Debug, Serialize)]
pub struct InputReceipt {
    pub target: RunRef,
    pub input_id: InputId,
    pub state: InputState,
    pub invocation_id: Option<InvocationId>,
    pub terminal_phase: Option<HostPhase>,
}
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PauseState {
    Requested,
    Paused,
    Resumed,
    Ended,
}
#[derive(Debug, Serialize)]
pub struct PauseReceipt {
    pub target: RunRef,
    pub pause_id: PauseId,
    pub state: PauseState,
    pub end_reason: Option<String>,
}
#[derive(Debug, Serialize)]
pub struct RunControl {
    pub target: RunRef,
    pub phase: HostPhase,
    pub deadline_unix: String,
    pub steps: u32,
    pub max_steps: u32,
    pub model_invocations: u32,
    pub max_model_invocations: u32,
    pub committed_model_responses: u32,
    pub queued_inputs: u32,
    pub stop_reason: Option<String>,
}
#[derive(Debug, Serialize)]
pub struct ToolView {
    pub target: RunRef,
    pub revision: String,
    pub tools: Vec<ReadTool>,
}
#[derive(Debug, Serialize)]
pub struct CapturedTool {
    pub name: String,
    pub version: String,
    pub execution_sha256: String,
}
#[derive(Debug, Serialize)]
pub struct CapturedToolView {
    pub target: RunRef,
    pub invocation_id: InvocationId,
    pub selection_revision: Option<String>,
    pub catalogue_revision: String,
    pub document_sha256: String,
    pub tools: Vec<CapturedTool>,
}
#[derive(Debug, Serialize)]
pub struct QuoteProof {
    pub invocation_id: String,
    pub answer_sha256: String,
    pub sources_sha256: String,
    pub source_count: u8,
}
#[derive(Debug, Serialize, Deserialize, Clone, Copy, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum DerivedPurpose {
    Summary,
    Memory,
    Title,
}
impl DerivedPurpose {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Summary => "summary",
            Self::Memory => "memory",
            Self::Title => "title",
        }
    }
}
#[derive(Debug, Serialize)]
pub struct NativeUsageFact {
    pub fact_id: String,
    pub sequence: String,
    pub aggregation: &'static str,
    pub input_tokens: String,
    pub output_tokens: String,
}
#[derive(Debug, Serialize)]
pub struct InvocationAttribution {
    pub root_run: String,
    pub run_id: String,
    pub invocation_id: String,
    pub owner: String,
    pub attempt: String,
    pub segment: String,
    pub purpose: crate::InvocationPurpose,
    pub state: String,
    pub price_version: Option<String>,
    pub billing_basis: &'static str,
    pub usage: Option<NativeUsageFact>,
}
#[derive(Debug, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Outcome {
    InvocationAttribution {
        target: RunRef,
        receipt: InvocationAttribution,
    },
    ModelRoute {
        target: RunRef,
        route: Option<crate::provider_route::ProviderRoute>,
    },
    QuoteProof {
        target: RunRef,
        receipt: Option<QuoteProof>,
    },
    ActivePause {
        target: RunRef,
        receipt: Option<PauseReceipt>,
    },
    Pause {
        receipt: PauseReceipt,
    },
    ToolView {
        view: ToolView,
    },
    InvocationToolView {
        view: CapturedToolView,
    },
    InputHistory {
        page: InputHistoryPage,
    },
    Input {
        receipt: InputReceipt,
    },
    Control {
        snapshot: RunControl,
    },
    ThreadCreated {
        thread_id: ThreadId,
    },
    RunReceipt {
        target: RunRef,
        phase: HostPhase,
    },
    Events {
        page: EventPage,
    },
    ToolReview {
        binding: ApprovalBinding,
        arguments: serde_json::Value,
    },
    ToolApproved {
        binding: ApprovalBinding,
    },
    CancellationRecorded {
        target: RunRef,
        phase: HostPhase,
    },
    Error {
        code: HostCode,
    },
}
#[derive(Debug, Serialize)]
pub struct HostReply {
    pub schema_version: u16,
    pub result: Outcome,
}
impl HostReply {
    pub fn new(result: Outcome) -> Self {
        Self {
            schema_version: 1,
            result,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn invalid_version_and_unknown_writes_are_distinguished_before_any_host_action() {
        assert_eq!(
            HostRequest::decode(br#"{"schema_version":2,"command":{"type":"new_mutation"}}"#)
                .expect_err("new version"),
            HostCode::UnsupportedVersion
        );
        for bytes in [br#"{"schema_version":1,"command":{"type":"new_mutation"}}"#.as_slice(),
            br#"{"schema_version":1,"command":{"type":"create_thread","thread_id":"legacy:run"}}"#,
            br#"{"schema_version":1,"command":{"type":"create_thread","thread_id":"thread:ok","approval":true}}"#,
            br#"{"schema_version":1,"schema_version":1,"command":{"type":"create_thread","thread_id":"thread:ok"}}"#]{
            assert_eq!(HostRequest::decode(bytes).expect_err("invalid command"),HostCode::InvalidRequest);
        }
        assert!(HostRequest::decode(br#"{"schema_version":1,"command":{"type":"create_thread","thread_id":"thread:ok"}}"#).is_ok());
    }
}
