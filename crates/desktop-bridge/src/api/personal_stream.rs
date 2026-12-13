//! Plain text for display. Committed content always replaces transient text.
use super::{
    host::BridgeError,
    personal_jobs::JobLogin,
    personal_order::OrderReceipt,
    personal_result::{TextAnswer, TextResultKey},
};
use crate::host::{
    personal_jobs::{self, Purpose},
    personal_stream,
};

#[derive(Clone)]
pub struct LiveTextFrame {
    pub receipt: OrderReceipt,
    pub connection_generation: String,
    pub stream_id: String,
    pub event_seq: String,
    pub version: String,
    pub attempt_id: Option<String>,
    pub attempt_number: Option<u16>,
    pub attempt_reset: bool,
    pub preview_seq: Option<String>,
    pub temporary: Option<String>,
    pub committed: Option<TextAnswer>,
}
pub async fn begin_stream_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::TextStream, handle, local_certificate_pem).await
}
pub async fn confirm_stream_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::TextStream, handle, pairing_handle, proof).await
}
pub async fn disconnect_stream_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::TextStream, handle, pairing_handle).await
}
pub async fn observe_personal_text(
    handle: String,
    pairing_handle: String,
    key: TextResultKey,
) -> Result<LiveTextFrame, BridgeError> {
    personal_stream::observe(handle, pairing_handle, key).await
}
