//! Local read-only workflows. Host-controlled sources, non-executable output.
use super::host::{BridgeError, HostWorkspaceRef};
use crate::host::workflows;
#[derive(Debug, Clone, serde::Serialize, PartialEq, Eq)]
pub struct WorkflowSource {
    pub path: String,
    pub sha256: String,
    pub bytes: u32,
}
#[derive(Debug, Clone)]
pub struct WorkflowReview {
    pub id: String,
    pub approval: String,
    pub kind: String,
    pub files: Vec<WorkflowSource>,
    pub model_id: Option<String>,
    pub model_label: Option<String>,
    pub expires_unix: String,
    pub model_input: Option<String>,
}
#[derive(Debug, Clone)]
pub struct WorkflowReport {
    pub id: String,
    pub text: String,
    pub model_notes: Option<String>,
    pub elapsed_ms: String,
    pub findings: u32,
}
#[derive(Debug, Clone)]
pub struct WorkflowUsage {
    pub attempts: u32,
    pub completed: u32,
    pub active_days: u32,
    pub execution_ms: String,
    pub manual_ms: String,
    pub compared_ms: String,
    pub comparisons: u32,
}
pub async fn prepare_workflow(
    handle: String,
    workspace: HostWorkspaceRef,
    kind: String,
    files: Vec<String>,
    with_model: bool,
) -> Result<WorkflowReview, BridgeError> {
    workflows::prepare(handle, workspace, kind, files, with_model).await
}
pub async fn run_workflow(
    handle: String,
    workspace: HostWorkspaceRef,
    id: String,
    approval: String,
    manual_ms: Option<u32>,
) -> Result<WorkflowReport, BridgeError> {
    workflows::run(handle, workspace, id, approval, manual_ms).await
}
pub async fn validate_workflow(
    handle: String,
    workspace: HostWorkspaceRef,
    id: String,
) -> Result<(), BridgeError> {
    workflows::validate(handle, workspace, id).await
}
pub async fn cancel_workflow(handle: String, id: String) -> Result<(), BridgeError> {
    crate::actor::cancel_workflow(&handle, &id)
}
pub async fn workflow_usage(
    handle: String,
    workspace: HostWorkspaceRef,
    kind: String,
) -> Result<WorkflowUsage, BridgeError> {
    workflows::usage(handle, workspace, kind).await
}
