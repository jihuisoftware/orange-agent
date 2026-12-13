//! Native cancellation review. Only an opaque one-use confirmation can send a POST.
use super::{
    host::BridgeError, personal_jobs::JobLogin, personal_order::OrderReceipt,
    personal_result::TextResultKey,
};
use crate::host::{
    personal_cancel,
    personal_jobs::{self, Purpose},
};

#[derive(Clone)]
pub struct CancellationReview {
    pub receipt: OrderReceipt,
    pub version: String,
    pub confirmation: Option<String>,
}

pub async fn begin_cancellation_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::TextCancel, handle, local_certificate_pem).await
}
pub async fn confirm_cancellation_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::TextCancel, handle, pairing_handle, proof).await
}
pub async fn disconnect_cancellation_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::TextCancel, handle, pairing_handle).await
}
pub async fn review_text_cancellation(
    handle: String,
    pairing_handle: String,
    key: TextResultKey,
) -> Result<CancellationReview, BridgeError> {
    personal_cancel::review(handle, pairing_handle, key).await
}
pub async fn request_text_cancellation(
    handle: String,
    pairing_handle: String,
    confirmation: String,
    confirmed: bool,
) -> Result<CancellationReview, BridgeError> {
    personal_cancel::request(handle, pairing_handle, confirmation, confirmed).await
}
