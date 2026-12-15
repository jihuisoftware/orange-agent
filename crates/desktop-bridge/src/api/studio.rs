//! Local conversation library. No network destinations or tool grants.
use super::host::{BridgeError, HostWorkspaceRef};
use crate::host::studio;

#[derive(Debug, Clone)]
pub struct StudioProject {
    pub id: String,
    pub revision: String,
    pub title: String,
    pub pinned: bool,
    pub workspace_id: Option<String>,
    pub locked: bool,
    pub sessions: u32,
}

#[derive(Debug, Clone)]
pub struct SessionHead {
    pub id: String,
    pub project_id: String,
    pub revision: String,
    pub title: String,
    pub pinned: bool,
    pub archived: bool,
    pub updated_unix: String,
    pub turn_count: u32,
    pub has_draft: bool,
    pub unconfirmed: bool,
}
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct StudioTurn {
    pub usage: Option<StudioUsage>,
    pub question: String,
    pub answer: String,
}
/// Only existing one-based turn numbers from the specified session revision.
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct StudioContext {
    pub ordinals: Vec<u32>,
    pub protocol: String,
    pub output_limit: u32,
}
#[derive(Debug, Clone, serde::Serialize, serde::Deserialize)]
pub struct StudioUsage {
    pub selection: StudioContext,
    pub input_tokens: Option<u32>,
    pub output_tokens: Option<u32>,
    pub elapsed_ms: u32,
}

#[derive(Debug, Clone)]
pub struct StudioSession {
    pub head: SessionHead,
    pub draft: String,
    pub turns: Vec<StudioTurn>,
    pub model_id: Option<String>,
}
pub async fn studio_projects(handle: String) -> Result<Vec<StudioProject>, BridgeError> {
    studio::projects(handle).await
}
pub async fn create_studio_project(
    handle: String,
    title: String,
    workspace: Option<HostWorkspaceRef>,
) -> Result<String, BridgeError> {
    studio::create_project(handle, title, workspace).await
}
pub async fn change_studio_project(
    handle: String,
    id: String,
    revision: String,
    action: String,
    value: String,
) -> Result<(), BridgeError> {
    studio::change_project(handle, id, revision, action, value).await
}
pub async fn studio_sessions(
    handle: String,
    project_id: String,
    query: String,
    archived: bool,
) -> Result<Vec<SessionHead>, BridgeError> {
    studio::sessions(handle, project_id, query, archived).await
}
pub async fn create_studio_session(
    handle: String,
    project_id: String,
) -> Result<StudioSession, BridgeError> {
    studio::create_session(handle, project_id).await
}
pub async fn open_studio_session(handle: String, id: String) -> Result<StudioSession, BridgeError> {
    studio::open(handle, id).await
}
pub async fn change_studio_session(
    handle: String,
    id: String,
    revision: String,
    action: String,
    value: String,
) -> Result<(), BridgeError> {
    studio::change_session(handle, id, revision, action, value).await
}
pub async fn fork_studio_session(
    handle: String,
    id: String,
    revision: String,
    turns: u32,
) -> Result<StudioSession, BridgeError> {
    studio::fork(handle, id, revision, turns).await
}
pub async fn send_studio_turn(
    handle: String,
    id: String,
    revision: String,
    request_id: String,
    model_id: String,
    question: String,
    selection: StudioContext,
) -> Result<StudioSession, BridgeError> {
    studio::send(
        handle, id, revision, request_id, model_id, question, selection,
    )
    .await
}

/// Transient SSE prefix. Not a durable model result.
pub async fn studio_preview(
    handle: String,
    request_id: String,
) -> Result<Option<String>, BridgeError> {
    crate::actor::studio_preview(&handle, &request_id)
}

#[derive(Clone, Debug)]
pub struct StudioAttachment {
    pub path: String,
    pub sha256: String,
    pub text: String,
    pub total_bytes: String,
    pub truncated: bool,
}

pub async fn studio_files(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    pattern: String,
) -> Result<Vec<String>, BridgeError> {
    studio::files(handle, project_id, scope, pattern).await
}
pub async fn studio_attachment(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    path: String,
) -> Result<StudioAttachment, BridgeError> {
    studio::attachment(handle, project_id, scope, path).await
}
/// One approved temporary question. No transcript, draft or tool dispatch.
pub async fn ask_studio_attachment(
    handle: String,
    project_id: String,
    scope: HostWorkspaceRef,
    attachment: StudioAttachment,
    request_id: String,
    model_id: String,
    question: String,
) -> Result<String, BridgeError> {
    studio::ask_attachment(
        handle, project_id, scope, attachment, request_id, model_id, question,
    )
    .await
}
