//! Separate result grant. Keep bearer keys and unprojected bytes inside Rust.
use super::{host::BridgeError, personal_jobs::JobLogin};
use crate::host::{
    personal_jobs::{self, Purpose},
    personal_result,
};

#[derive(Clone)]
pub struct TextResultKey {
    pub user_id: String,
    pub owner_id: String,
    pub invocation_id: String,
    pub job_id: String,
}

#[derive(Clone)]
pub struct TextAnswer {
    pub commit_id: String,
    pub text: String,
    pub text_sha256: String,
}

pub async fn begin_result_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::TextResult, handle, local_certificate_pem).await
}

pub async fn confirm_result_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::TextResult, handle, pairing_handle, proof).await
}

pub async fn disconnect_result_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::TextResult, handle, pairing_handle).await
}

pub async fn read_text_answer(
    handle: String,
    pairing_handle: String,
    key: TextResultKey,
) -> Result<TextAnswer, BridgeError> {
    personal_result::read(handle, pairing_handle, key).await
}
