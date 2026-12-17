//! Personal repository reads. No URL, filesystem location or write command.
use super::host::BridgeError;
use crate::host::github;

#[derive(Clone, Debug, serde::Serialize)]
pub struct GithubReadReview {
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
pub struct GithubRecord {
    pub repository: String,
    pub title: String,
    pub number: u32,
    pub state: String,
    pub text: String,
    pub truncated: bool,
}

#[derive(Debug)]
pub struct GithubReadResult {
    pub id: String,
    pub records: Vec<GithubRecord>,
    pub has_next: bool,
    pub requests: u32,
    pub excerpt: String,
}

pub async fn review_github_read(
    handle: String,
    repositories: Vec<String>,
    action: String,
    target: String,
    revision: String,
    page: u32,
    authenticated: bool,
) -> Result<GithubReadReview, BridgeError> {
    github::review(
        handle,
        repositories,
        action,
        target,
        revision,
        page,
        authenticated,
    )
    .await
}

pub async fn confirm_github_read(
    handle: String,
    id: String,
    digest: String,
    credential: Option<String>,
) -> Result<GithubReadResult, BridgeError> {
    github::confirm(handle, id, digest, credential).await
}

pub async fn discard_github_read(handle: String, id: String) -> Result<(), BridgeError> {
    github::discard(handle, id).await
}

pub async fn summarize_github_read(
    handle: String,
    id: String,
    excerpt: String,
    request_id: String,
    model_id: String,
) -> Result<String, BridgeError> {
    github::summarize(handle, id, excerpt, request_id, model_id).await
}
