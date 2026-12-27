//! One local profile, no backend URL, workspace credentials or tool execution.
use super::host::BridgeError;
use crate::host::goals;

/// The local checkpoint that was reviewed. No file grants or authorizations.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalOrigin {
    pub project_id: String,
    pub project_revision: String,
    pub session_id: String,
    pub session_revision: String,
}

/// Durable reservation, without prompts or a copy of the device answer.
/// Hydrate status from the local receipt whenever the goal is read.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalExecution {
    pub run_id: String,
    pub peer: String,
    pub fingerprint: String,
    pub model_sha256: String,
    pub token_limit: u32,
    pub total: u32,
    #[serde(skip)]
    pub completed: u32,
    #[serde(skip)]
    pub state: String,
    #[serde(skip)]
    pub validation: Option<String>,
}

/// These are user-authored requirements. No regular expressions or code.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalRules {
    pub format: String,
    pub fields: Vec<String>,
    pub forbidden: String,
    pub minimum_chars: u32,
    pub repair_once: bool,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalDelivery {
    pub rules: GoalRules,
    pub original: Option<String>,
    pub original_issues: Vec<String>,
    pub issues: Vec<String>,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalPlanningReceipt {
    pub peer: String,
    pub task: String,
    pub proof: String,
    pub state: String,
}
pub struct GoalPlanningPreview {
    pub review: super::owned_node::OwnedReview,
    pub path_label: String,
}
/// An exact half-open UTF-8 range into a retained output or the rejected draft.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalSpan {
    pub step: u32,
    pub rejected: bool,
    pub start: u32,
    pub end: u32,
    pub pinned: bool,
}
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalAttempt {
    pub task: String,
    pub proof: Option<String>,
    pub kind: String,
    pub step: u32,
    pub input_digest: String,
    pub spans: Vec<GoalSpan>,
    pub state: String,
}
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalAmendment {
    pub completed: u32,
    pub replaced: Vec<String>,
}
/// A guided task never changes execution location after the user freezes it.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalGuide {
    pub peer: Option<String>,
    pub maximum_steps: u32,
    pub attempts: Vec<GoalAttempt>,
    pub amendments: Vec<GoalAmendment>,
    pub suggestion: Option<String>,
}
pub struct GoalInputPreview {
    pub question: String,
    pub digest: String,
    pub kind: String,
    pub spans: Vec<GoalSpan>,
    pub device_review: Option<super::owned_node::OwnedReview>,
}
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalCheckpoint {
    pub id: String,
    pub revision: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<GoalOrigin>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution: Option<GoalExecution>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub delivery: Option<GoalDelivery>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub guide: Option<GoalGuide>,
    pub objective: String,
    pub criterion: String,
    pub proposal: String,
    pub steps: Vec<String>,
    pub outputs: Vec<String>,
    pub model_id: Option<String>,
    pub pending: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub planning: Option<GoalPlanningReceipt>,
    pub accepted: bool,
}

/// Freeze a per-step budget and target. Never dispatches.
pub async fn start_reviewed_goal(
    handle: String,
    id: String,
    revision: String,
    steps: Vec<String>,
    peer: Option<String>,
    allow_device_repair: bool,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::guide::start(handle, id, revision, steps, peer, allow_device_repair).await
}
pub async fn revise_guided_tail(
    handle: String,
    id: String,
    revision: String,
    remaining: Vec<String>,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::guide::revise(handle, id, revision, remaining).await
}
/// Builds a read-only preview. Pin text must occur verbatim in this goal's
/// earlier outputs. No client-provided history, prompt or tool scope.
pub async fn preview_guided_input(
    handle: String,
    id: String,
    revision: String,
    pin: String,
    replan: bool,
) -> Result<GoalInputPreview, BridgeError> {
    goals::guide::preview(handle, id, revision, pin, replan).await
}
pub async fn run_guided_local(
    handle: String,
    id: String,
    revision: String,
    pin: String,
    replan: bool,
    digest: String,
    request_id: String,
    model_id: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::guide::execute(
        handle, id, revision, pin, replan, digest, request_id, model_id,
    )
    .await
}
/// GET only. Cannot send a prompt to a peer.
pub async fn check_guided_receipt(
    handle: String,
    id: String,
    revision: String,
    task: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::guide::sync(handle, id, revision, task).await
}

#[derive(Debug, Clone)]
pub struct GoalSummary {
    pub id: String,
    pub revision: String,
    pub origin: Option<GoalOrigin>,
    pub execution: Option<GoalExecution>,
    pub delivery_state: Option<String>,
    pub title: String,
    pub total: u32,
    pub completed: u32,
    pub uncertain: bool,
    pub accepted: bool,
    pub updated_unix: String,
}

pub async fn create_text_goal(
    handle: String,
    objective: String,
    criterion: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::create(handle, objective, criterion).await
}
/// Changes only pre-approval checks. Does not authorize a model or device.
pub async fn set_goal_rules(
    handle: String,
    id: String,
    revision: String,
    rules: Option<GoalRules>,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::delivery::configure(handle, id, revision, rules).await
}
pub async fn create_studio_text_goal(
    handle: String,
    origin: GoalOrigin,
    objective: String,
    criterion: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::origin::create(handle, origin, objective, criterion).await
}
pub async fn list_studio_text_goals(
    handle: String,
    project_id: String,
    project_revision: String,
    session_id: Option<String>,
) -> Result<Vec<GoalSummary>, BridgeError> {
    goals::origin::list(handle, project_id, project_revision, session_id).await
}
pub async fn list_text_goals(handle: String) -> Result<Vec<GoalSummary>, BridgeError> {
    goals::list(handle).await
}
/// Resolve only the existing local reservation. Never contact a peer here.
pub async fn goal_execution_device(
    handle: String,
    id: String,
    revision: String,
) -> Result<super::owned_node::OwnedDevice, BridgeError> {
    goals::execution::device(handle, id, revision).await
}
/// Prepares the saved objective only. No access to criteria, files, tools or history.
pub async fn preview_device_goal_plan(
    handle: String,
    id: String,
    revision: String,
    peer: String,
) -> Result<GoalPlanningPreview, BridgeError> {
    goals::planning::preview(handle, id, revision, peer).await
}
pub async fn check_device_goal_plan(
    handle: String,
    id: String,
    revision: String,
    task: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::planning::sync(handle, id, revision, task).await
}
/// Stop waiting locally without cancelling, resubmitting or approving any step.
pub async fn detach_device_goal_plan(
    handle: String,
    id: String,
    revision: String,
    task: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::planning::detach(handle, id, revision, task).await
}
pub async fn load_text_goal_revision(
    handle: String,
    id: String,
    revision: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::load_revision(handle, id, revision).await
}
pub async fn load_text_goal(handle: String, id: String) -> Result<GoalCheckpoint, BridgeError> {
    goals::load(handle, id).await
}
/// None saves an unapproved draft. Only an explicit reviewed step list freezes a plan.
pub async fn edit_text_goal(
    handle: String,
    id: String,
    revision: String,
    proposal: String,
    approved_steps: Option<Vec<String>>,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::edit(handle, id, revision, proposal, approved_steps).await
}
pub async fn run_text_goal_step(
    handle: String,
    id: String,
    revision: String,
    request_id: String,
    model_id: String,
    retry_uncertain: bool,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::run(handle, id, revision, request_id, model_id, retry_uncertain).await
}
pub async fn accept_text_goal(
    handle: String,
    id: String,
    revision: String,
) -> Result<GoalCheckpoint, BridgeError> {
    goals::accept(handle, id, revision).await
}
pub async fn delete_text_goal(
    handle: String,
    id: String,
    revision: String,
) -> Result<(), BridgeError> {
    goals::delete(handle, id, revision).await
}
