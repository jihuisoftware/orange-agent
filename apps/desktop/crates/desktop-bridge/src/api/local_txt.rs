//! Local-only TXT review. None of these calls accepts network credentials or a URL.
use super::host::{BridgeError, HostWorkspaceRef};
use crate::host::local_txt;

#[derive(Debug, Clone)]
pub struct TextReview {
    pub request_id: String,
    pub review_digest: String,
    pub path: String,
    pub version: String,
    pub bytes: u32,
    pub content: String,
    pub question: String,
    pub model_id: String,
    pub model_name: String,
    pub location: String,
    pub expires_unix: String,
    pub history: Vec<TextTurn>,
}

#[derive(Debug, Clone, serde::Serialize, serde::Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct TextTurn {
    pub request_id: String,
    pub question: String,
    pub answer: String,
    pub model_id: String,
    pub expires_unix: String,
}

#[derive(Debug, Clone)]
pub struct TextHistory {
    /// Fresh read from the active grant, never stored in the journal.
    pub source: String,
    pub path: String,
    pub version: String,
    pub turns: Vec<TextTurn>,
    pub uncertain_request: Option<String>,
}

pub async fn preview_local_txt(
    handle: String,
    workspace: HostWorkspaceRef,
    relative_path: String,
    question: String,
    previous: Option<String>,
) -> Result<TextReview, BridgeError> {
    local_txt::preview(handle, workspace, relative_path, question, previous).await
}

pub async fn confirm_local_txt(
    handle: String,
    workspace: HostWorkspaceRef,
    request_id: String,
    review_digest: String,
    confirmed: bool,
) -> Result<TextHistory, BridgeError> {
    local_txt::confirm(handle, workspace, request_id, review_digest, confirmed).await
}

pub async fn cancel_local_txt(handle: String, request_id: String) -> Result<(), BridgeError> {
    crate::actor::cancel_txt(&handle, &request_id)
}

pub async fn inspect_local_txt(
    handle: String,
    workspace: HostWorkspaceRef,
    relative_path: String,
) -> Result<TextHistory, BridgeError> {
    local_txt::inspect(handle, workspace, relative_path).await
}

pub async fn forget_local_txt(
    handle: String,
    workspace: HostWorkspaceRef,
    relative_path: String,
    version: String,
    last_request: String,
) -> Result<(), BridgeError> {
    local_txt::forget(handle, workspace, relative_path, version, last_request).await
}
