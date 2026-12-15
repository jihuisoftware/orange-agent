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
#[derive(Debug, Clone)]
pub struct StudioTurn {
    pub question: String,
    pub answer: String,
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
) -> Result<StudioSession, BridgeError> {
    studio::send(handle, id, revision, request_id, model_id, question).await
}
