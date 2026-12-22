//! Personal repository reads. No URL, filesystem location or write command.
use super::host::BridgeError;
use crate::host::repository;

#[derive(Clone, Debug, serde::Serialize)]
pub struct RepositoryReadReview {
    pub provider: String,
    pub id: String,
    pub digest: String,
    pub repositories: Vec<String>,
    pub action: String,
    pub target: String,
    pub revision: String,
    pub page: u32,
    pub authenticated: bool,
    pub max_requests: u32,
}

#[derive(Debug)]
pub struct RepositoryRecord {
    pub repository: String,
    pub title: String,
    pub number: u32,
    pub state: String,
    pub text: String,
    pub truncated: bool,
}

#[derive(Debug)]
pub struct RepositoryReadResult {
    pub provider: String,
    pub id: String,
    pub records: Vec<RepositoryRecord>,
    pub has_next: bool,
    pub requests: u32,
    pub excerpt: String,
}

/// Scope selected for review. Permit identity and limits are issued by the host.
pub struct RepositoryReadRequest {
    pub provider: String,
    pub repositories: Vec<String>,
    pub action: String,
    pub target: String,
    pub revision: String,
    pub page: u32,
    pub authenticated: bool,
}

pub async fn review_repository_read_v2(
    handle: String,
    request: RepositoryReadRequest,
) -> Result<RepositoryReadReview, BridgeError> {
    repository::review(handle, request).await
}

pub async fn confirm_repository_read(
    handle: String,
    id: String,
    digest: String,
    credential: Option<String>,
) -> Result<RepositoryReadResult, BridgeError> {
    repository::confirm(handle, id, digest, credential).await
}

pub async fn discard_repository_read(handle: String, id: String) -> Result<(), BridgeError> {
    repository::discard(handle, id).await
}

pub async fn summarize_repository_read(
    handle: String,
    id: String,
    excerpt: String,
    request_id: String,
    model_id: String,
) -> Result<String, BridgeError> {
    repository::summarize(handle, id, excerpt, request_id, model_id).await
}
