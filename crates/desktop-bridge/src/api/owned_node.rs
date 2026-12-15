//! No method here accepts account credentials or a fallback route.
use super::host::BridgeError;
use crate::host::owned_node as node;

#[derive(Clone, Debug)]
pub struct OwnedDevice {
    pub device: String,
    pub peer: String,
    pub endpoint: String,
    pub backend: String,
    pub state: String,
}
#[derive(Clone, Debug)]
pub struct OwnedReview {
    pub review_id: String,
    pub digest: String,
    pub device: String,
    pub peer: String,
    pub endpoint: String,
    pub backend: String,
    pub model_sha256: String,
    pub expires_unix: String,
    pub question: Option<String>,
    pub output_limit: Option<u32>,
}
#[derive(Clone, Debug)]
pub struct OwnedTask {
    pub id: String,
    pub peer: String,
    pub phase: String,
    pub approval: String,
    pub result: Option<String>,
    pub expires_unix: Option<String>,
}
pub async fn list_owned_devices(handle: String) -> Result<Vec<OwnedDevice>, BridgeError> {
    node::devices(handle).await
}
pub async fn review_owned_pair(
    handle: String,
    offer_json: String,
) -> Result<OwnedReview, BridgeError> {
    node::review_pair(handle, offer_json).await
}
pub async fn review_owned_text(
    handle: String,
    peer: String,
    text: String,
) -> Result<OwnedReview, BridgeError> {
    node::review_text(handle, peer, text).await
}
pub async fn discard_owned_review(handle: String, review_id: String) -> Result<(), BridgeError> {
    node::discard(handle, review_id).await
}
pub async fn confirm_owned_action(
    handle: String,
    review_id: String,
    digest: String,
) -> Result<(), BridgeError> {
    node::confirm(handle, review_id, digest).await
}
pub async fn inspect_owned_device(
    handle: String,
    peer: String,
) -> Result<OwnedDevice, BridgeError> {
    node::check(handle, peer).await
}
pub async fn revoke_owned_device(handle: String, peer: String) -> Result<(), BridgeError> {
    node::revoke(handle, peer).await
}
pub async fn list_owned_tasks(handle: String, peer: String) -> Result<Vec<OwnedTask>, BridgeError> {
    node::tasks(handle, peer).await
}
pub async fn inspect_owned_task(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedTask, BridgeError> {
    node::task(handle, peer, id, node::Action::Read).await
}
pub async fn cancel_owned_task(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedTask, BridgeError> {
    node::task(handle, peer, id, node::Action::Cancel).await
}
pub async fn forget_owned_task(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedTask, BridgeError> {
    node::task(handle, peer, id, node::Action::Delete).await
}

#[derive(Clone, Debug)]
pub struct OwnedRunStep {
    pub text: String,
    pub previous: bool,
    pub required_text: String,
    pub max_tokens: u32,
    pub delay_seconds: u32,
}
#[derive(Clone, Debug)]
pub struct OwnedRunReview {
    pub id: String,
    pub device: OwnedDevice,
    pub steps: Vec<OwnedRunStep>,
    pub model_sha256: String,
    pub start_unix: String,
    pub deadline_unix: String,
    pub approve_by_unix: String,
    pub fingerprint: String,
    pub approvals: Vec<String>,
}
#[derive(Clone, Debug)]
pub struct OwnedRun {
    pub id: String,
    pub peer: String,
    pub fingerprint: String,
    pub state: String,
    pub total: u32,
    pub completed: u32,
    pub deadline_unix: String,
    pub next_unix: Option<String>,
    pub expires_unix: Option<String>,
    pub result: Option<String>,
}

pub async fn review_owned_run(
    handle: String,
    peer: String,
    steps: Vec<OwnedRunStep>,
    start_delay: u32,
    window_seconds: u32,
) -> Result<OwnedRunReview, BridgeError> {
    node::schedule::review(handle, peer, steps, start_delay, window_seconds).await
}
pub async fn discard_owned_run(handle: String, id: String) -> Result<(), BridgeError> {
    node::schedule::discard(handle, id).await
}
pub async fn submit_owned_run(
    handle: String,
    id: String,
    approvals: Vec<String>,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::submit(handle, id, approvals).await
}
pub async fn list_owned_runs(handle: String, peer: String) -> Result<Vec<OwnedRun>, BridgeError> {
    node::schedule::list(handle, peer).await
}
pub async fn sync_owned_run(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::act(handle, peer, id, node::Action::Read).await
}
pub async fn cancel_owned_run(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::act(handle, peer, id, node::Action::Cancel).await
}
pub async fn forget_owned_run(
    handle: String,
    peer: String,
    id: String,
) -> Result<OwnedRun, BridgeError> {
    node::schedule::act(handle, peer, id, node::Action::Delete).await
}
