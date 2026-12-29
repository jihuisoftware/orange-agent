//! Versioned local text-only collaboration, with explicit dependency sharing.
use super::{goals::GoalOrigin, host::BridgeError};
use crate::host::collaboration as engine;
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentAssignment {
    pub slot: String,
    pub role: String,
    pub instruction: String,
    pub inputs: Vec<String>,
    pub required_text: String,
    pub quote_input: Option<String>,
    pub forbidden_text: String,
    pub limit: u32,
    pub repair_once: bool,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MissionPlan {
    /// None selects the original Orange execution path. "codex" is
    /// resolved to a concrete capability fingerprint before approval.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub engine: Option<String>,
    /// Two independent writers may share one approved dispatch.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parallel: Option<bool>,
    pub objective: String,
    pub assignments: Vec<AgentAssignment>,
    pub budget: u32,
    pub automatic: bool,
    pub delay_seconds: u32,
    pub window_seconds: u32,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AgentProgress {
    pub state: String,
    pub output: Option<String>,
    pub issue: Option<String>,
    pub attempts: u32,
    pub spent: u32,
    pub estimated: bool,
    pub request: Option<String>,
}
/// A reference to an exact writer output. The host never interpolates a
/// caller-supplied replacement string into the final document.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MissionPick {
    pub field: String,
    pub slot: String,
    pub line: u32,
}
#[derive(Debug, Clone)]
pub struct MissionOption {
    pub source: MissionPick,
    pub value: String,
}
#[derive(Debug, Clone)]
pub struct MissionField {
    pub name: String,
    pub current: Option<String>,
    pub options: Vec<MissionOption>,
}
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct MissionResolution {
    pub review_revision: String,
    pub picks: Vec<MissionPick>,
    pub output: String,
    pub digest: String,
}
/// Only the host can load this prior review. No instruction or result from it
/// is implicitly added to another role's model input.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MissionBaseline {
    pub slot: String,
    pub revision: String,
    pub digest: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MissionPlacement {
    pub slot: String,
    pub model_id: String,
    pub label: String,
    pub resource: String,
}
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Mission {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub placements: Option<Vec<MissionPlacement>>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<GoalOrigin>,
    /// Derived every time from the same selector used for dispatch.
    #[serde(skip)]
    pub next_slots: Option<Vec<String>>,
    pub id: String,
    pub revision: String,
    pub plan: MissionPlan,
    pub model_id: String,
    pub model_label: String,
    pub approval: String,
    /// The draft version covered by this approval, unchanged during execution.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approval_revision: Option<String>,
    pub state: String,
    pub start_unix: String,
    pub expires_unix: String,
    pub progress: Vec<AgentProgress>,
    /// Computed from original role outputs. Never trusted from persisted JSON.
    #[serde(skip)]
    pub merge_conflicts: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolution: Option<MissionResolution>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub baseline: Option<MissionBaseline>,
    pub spent: u32,
}
#[derive(Debug, Clone)]
pub struct MissionSummary {
    pub origin: Option<GoalOrigin>,
    pub budget: u32,
    pub spent: u32,
    pub ready: u32,
    pub waiting: u32,
    pub blocked: u32,
    pub next_role: Option<String>,
    pub issue: Option<String>,
    pub id: String,
    pub revision: String,
    pub title: String,
    pub state: String,
    pub completed: u32,
    pub total: u32,
    pub automatic: bool,
    pub start_unix: String,
    pub expires_unix: String,
}
/// Local planning only. A fresh studio draft has no inference destination.
pub async fn save_studio_mission(
    handle: String,
    origin: GoalOrigin,
    plan: MissionPlan,
) -> Result<MissionSummary, BridgeError> {
    engine::origin::create(handle, origin, plan).await
}

pub async fn list_studio_missions(
    handle: String,
    project_id: String,
    project_revision: String,
    session_id: String,
) -> Result<Vec<MissionSummary>, BridgeError> {
    engine::origin::list(handle, project_id, project_revision, session_id).await
}

/// Select a model for an unapproved draft. This changes the approval digest.
pub async fn distribute_mission_draft(
    handle: String,
    id: String,
    revision: String,
) -> Result<Mission, BridgeError> {
    engine::placement::assign(handle, id, revision).await
}
pub async fn assign_mission_target(
    handle: String,
    id: String,
    revision: String,
    peer: Option<String>,
) -> Result<Mission, BridgeError> {
    engine::origin::assign(handle, id, revision, peer).await
}

pub async fn create_mission(handle: String, plan: MissionPlan) -> Result<Mission, BridgeError> {
    engine::create(handle, plan).await
}
/// Without a proof return an in-memory proposal only. A matching approval
/// saves it paused, retaining the current deadline and original reservations.
pub async fn revise_mission_branch(
    handle: String,
    id: String,
    revision: String,
    slot: String,
    instruction: String,
    approval: Option<String>,
) -> Result<Mission, BridgeError> {
    engine::revise::branch(handle, id, revision, slot, instruction, approval).await
}
pub async fn read_mission_baseline(
    handle: String,
    id: String,
    revision: String,
) -> Result<Mission, BridgeError> {
    engine::revise::prior(handle, id, revision).await
}
pub async fn restore_mission_review(
    handle: String,
    id: String,
    revision: String,
    baseline_digest: String,
) -> Result<Mission, BridgeError> {
    engine::revise::restore(handle, id, revision, baseline_digest).await
}
pub async fn mission_merge_fields(
    handle: String,
    id: String,
    revision: String,
) -> Result<Vec<MissionField>, BridgeError> {
    engine::merge::fields(handle, id, revision).await
}
pub async fn preview_mission_merge(
    handle: String,
    id: String,
    revision: String,
    picks: Vec<MissionPick>,
) -> Result<MissionResolution, BridgeError> {
    engine::merge::preview(handle, id, revision, picks).await
}
pub async fn accept_mission_merge(
    handle: String,
    id: String,
    revision: String,
    picks: Vec<MissionPick>,
    approval: String,
) -> Result<Mission, BridgeError> {
    engine::merge::accept(handle, id, revision, picks, approval).await
}
/// Save only. Neither this operation nor plan approval authorizes a device request.
pub async fn create_device_mission(
    handle: String,
    plan: MissionPlan,
    peer: String,
) -> Result<Mission, BridgeError> {
    engine::device::create(handle, plan, peer).await
}
/// Confirm the exact single-use review with confirm_owned_action.
pub async fn review_device_assignment(
    handle: String,
    id: String,
    revision: String,
) -> Result<super::owned_node::OwnedReview, BridgeError> {
    engine::device::preview(handle, id, revision).await
}
/// Read only the original device operation. Never sends a new question.
pub async fn sync_device_assignment(
    handle: String,
    id: String,
    revision: String,
) -> Result<Mission, BridgeError> {
    engine::device::sync(handle, id, revision).await
}
/// Changes a saved, unapproved draft in place. This cannot start a step.
pub async fn edit_mission_draft(
    handle: String,
    id: String,
    revision: String,
    plan: MissionPlan,
) -> Result<Mission, BridgeError> {
    engine::edit_draft(handle, id, revision, plan).await
}
pub async fn list_missions(handle: String) -> Result<Vec<MissionSummary>, BridgeError> {
    engine::list(handle).await
}
/// Only opens the version selected in the workbench. Does not reserve work.
pub async fn load_mission_revision(
    handle: String,
    id: String,
    revision: String,
) -> Result<Mission, BridgeError> {
    engine::selected(handle, id, revision).await
}
pub async fn load_mission(handle: String, id: String) -> Result<Mission, BridgeError> {
    engine::load(handle, id).await
}
pub async fn approve_mission(
    handle: String,
    id: String,
    revision: String,
    approval: String,
) -> Result<Mission, BridgeError> {
    engine::approve(handle, id, revision, approval).await
}
pub async fn advance_mission(
    handle: String,
    id: String,
    revision: String,
    automatic: bool,
) -> Result<Mission, BridgeError> {
    engine::advance(handle, id, revision, automatic).await
}
pub async fn control_mission(
    handle: String,
    id: String,
    revision: String,
    action: String,
) -> Result<Mission, BridgeError> {
    engine::control(handle, id, revision, action).await
}
pub async fn retry_mission_assignment(
    handle: String,
    id: String,
    revision: String,
    slot: String,
) -> Result<Mission, BridgeError> {
    engine::retry(handle, id, revision, slot).await
}
pub async fn delete_mission(
    handle: String,
    id: String,
    revision: String,
) -> Result<(), BridgeError> {
    engine::delete(handle, id, revision).await
}

/// Compile a manual draft locally, with no persistence or model call.
pub async fn suggest_mission_graph(
    objective: String,
    required_text: String,
    codex: bool,
) -> Result<MissionPlan, BridgeError> {
    engine::graph::suggest(objective, required_text, codex)
}

/// No approval: return the proposed paused graph without persisting it.
/// Exact digest: apply only to the reviewed version, still paused.
pub async fn replan_mission_assignment(
    handle: String,
    id: String,
    revision: String,
    slot: String,
    approval: Option<String>,
) -> Result<Mission, BridgeError> {
    engine::replan::review(handle, id, revision, slot, approval).await
}

/// Preview all settled corrections, or commit the exact reviewed graph while paused.
pub async fn replan_mission_failures(
    handle: String,
    id: String,
    revision: String,
    approval: Option<String>,
) -> Result<Mission, BridgeError> {
    engine::replan::review_set(handle, id, revision, approval).await
}
