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
