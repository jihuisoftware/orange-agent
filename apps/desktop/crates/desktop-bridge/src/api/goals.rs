//! One local profile, no backend URL, workspace credentials or tool execution.
use super::host::BridgeError;
use crate::host::goals;

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GoalCheckpoint {
    pub id: String,
    pub revision: String,
    pub objective: String,
    pub criterion: String,
    pub proposal: String,
    pub steps: Vec<String>,
    pub outputs: Vec<String>,
    pub model_id: Option<String>,
    pub pending: Option<String>,
    pub accepted: bool,
}

#[derive(Debug, Clone)]
pub struct GoalSummary {
    pub id: String,
    pub revision: String,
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
pub async fn list_text_goals(handle: String) -> Result<Vec<GoalSummary>, BridgeError> {
    goals::list(handle).await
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
