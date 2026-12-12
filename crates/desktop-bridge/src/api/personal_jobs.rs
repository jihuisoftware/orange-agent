//! The operation can only query job metadata. No submit, input or cancel path.
use super::host::BridgeError;

#[derive(Debug, Clone)]
pub struct PersonalJobStatus {
    pub user_id: String,
    pub owner_id: String,
    pub job_id: String,
    pub execution_state: String,
    pub settlement_state: String,
    pub reserved: String,
    pub charge: Option<String>,
    pub version: String,
}

/// A missing job_id reopens the last locally remembered job after authentication.
pub async fn read_personal_job(
    handle: String,
    credential: String,
    local_certificate_pem: Option<String>,
    job_id: Option<String>,
) -> Result<PersonalJobStatus, BridgeError> {
    crate::host::personal_jobs::read(handle, credential, local_certificate_pem, job_id).await
}
pub async fn clear_personal_job_read(handle: String) -> Result<(), BridgeError> {
    crate::host::personal_jobs::clear(handle).await
}
/// Remove only the local bookmark and invalidate any in-flight response.
pub async fn forget_personal_job(
    handle: String,
    credential: String,
    local_certificate_pem: Option<String>,
    expected_job_id: String,
) -> Result<(), BridgeError> {
    crate::host::personal_jobs::forget(handle, credential, local_certificate_pem, expected_job_id)
        .await
}

#[derive(Clone)]
pub struct JobLogin {
    pub pairing_id: String,
    pub login_url: String,
    pub pairing_handle: String,
}
pub async fn begin_job_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    crate::host::personal_jobs::begin(
        crate::host::personal_jobs::Purpose::Job,
        handle,
        local_certificate_pem,
    )
    .await
}
pub async fn confirm_job_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    crate::host::personal_jobs::confirm(
        crate::host::personal_jobs::Purpose::Job,
        handle,
        pairing_handle,
        proof,
    )
    .await
}
pub async fn disconnect_job_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    crate::host::personal_jobs::disconnect(
        crate::host::personal_jobs::Purpose::Job,
        handle,
        pairing_handle,
    )
    .await
}
