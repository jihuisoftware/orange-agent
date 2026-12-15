//! The native bridge never accepts a file path, endpoint or model instruction.
use super::{host::BridgeError, personal_jobs::JobLogin};
use crate::host::{
    personal_jobs::{self, Purpose},
    personal_media as media,
};

#[derive(Clone)]
pub struct AttachmentInfo {
    pub upload_id: String,
    pub version_id: String,
    pub sha256: String,
    pub media_type: String,
    pub bytes: u32,
    pub state: String,
    pub due_unix: Option<String>,
    pub protected: bool,
    pub expired: bool,
}
#[derive(Clone)]
pub struct MediaLimits {
    pub formats: Vec<String>,
    pub png_bytes: u32,
    pub png_side: u32,
    pub png_pixels: u32,
    pub wav_bytes: u32,
    pub wav_seconds: u32,
    pub text_bytes: u32,
    pub staging_seconds: u32,
    pub published_seconds: u32,
}
#[derive(Clone)]
pub struct PendingAttachment {
    pub upload_id: String,
    pub deleting: bool,
}
#[derive(Clone)]
pub struct AttachmentPage {
    pub user_id: String,
    pub owner_id: String,
    pub items: Vec<AttachmentInfo>,
    pub limits: MediaLimits,
    pub next_cursor: Option<String>,
    pub pending: Vec<PendingAttachment>,
}
#[derive(Clone)]
pub struct AttachmentPreview {
    pub bytes: u32,
    pub sha256: String,
    pub media_type: String,
    pub width: u32,
    pub height: u32,
    pub rate: u32,
    pub channels: u16,
    pub duration_ms: u32,
    pub peaks: Vec<u16>,
    pub characters: u32,
}
#[derive(Clone)]
pub struct AttachmentDraft {
    pub upload_id: String,
    pub confirmation: String,
    pub preview: AttachmentPreview,
}
pub struct DownloadedAttachment {
    pub preview: AttachmentPreview,
    pub content: Vec<u8>,
}
pub async fn begin_media_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::Media, handle, local_certificate_pem).await
}
pub async fn confirm_media_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::Media, handle, pairing_handle, proof).await
}
pub async fn disconnect_media_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::Media, handle, pairing_handle).await
}
pub async fn list_attachments(
    handle: String,
    pairing_handle: String,
    after: Option<String>,
) -> Result<AttachmentPage, BridgeError> {
    media::list(handle, pairing_handle, after).await
}
pub async fn prepare_attachment(
    handle: String,
    pairing_handle: String,
    extension: String,
    content: Vec<u8>,
) -> Result<AttachmentDraft, BridgeError> {
    media::prepare(handle, pairing_handle, extension, content).await
}
pub async fn discard_attachment(handle: String, pairing_handle: String) -> Result<(), BridgeError> {
    media::discard(handle, pairing_handle).await
}
pub async fn upload_attachment(
    handle: String,
    pairing_handle: String,
    confirmation: String,
    confirmed: bool,
    content: Vec<u8>,
) -> Result<String, BridgeError> {
    media::write(
        handle,
        pairing_handle,
        confirmation,
        confirmed,
        Some(content),
    )
    .await
}
pub async fn prepare_attachment_deletion(
    handle: String,
    pairing_handle: String,
    upload_id: String,
    version_id: String,
) -> Result<String, BridgeError> {
    media::prepare_delete(handle, pairing_handle, upload_id, version_id).await
}
pub async fn delete_attachment(
    handle: String,
    pairing_handle: String,
    confirmation: String,
    confirmed: bool,
) -> Result<String, BridgeError> {
    media::write(handle, pairing_handle, confirmation, confirmed, None).await
}
pub async fn download_attachment(
    handle: String,
    pairing_handle: String,
    upload_id: String,
    version_id: String,
) -> Result<DownloadedAttachment, BridgeError> {
    media::download(handle, pairing_handle, upload_id, version_id).await
}
pub async fn recover_attachment(
    handle: String,
    pairing_handle: String,
    upload_id: String,
) -> Result<String, BridgeError> {
    media::recover(handle, pairing_handle, upload_id).await
}

/// Inspect one explicit local file without an account or upload authorization.
pub async fn inspect_local_media(
    file_type: String,
    content: Vec<u8>,
) -> Result<AttachmentPreview, BridgeError> {
    media::inspect_local(file_type, content).await
}
