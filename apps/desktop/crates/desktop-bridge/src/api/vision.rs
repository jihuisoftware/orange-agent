//! Local image questions. No endpoint, executable, tool choice or model URL comes from UI.
use super::{host::BridgeError, personal_media::AttachmentPreview};
use crate::host::vision;

pub struct VisionAsset {
    pub kind: String,
    pub filename: String,
    pub bytes: u32,
    pub sha256: String,
    pub state: String,
}
pub struct VisionPreview {
    pub ticket: String,
    pub image: AttachmentPreview,
    pub question: String,
    pub digest: String,
}
pub struct VisionReply {
    pub text: String,
    pub input_tokens: u32,
    pub output_tokens: u32,
    pub image_sha256: String,
}
pub async fn vision_assets(handle: String) -> Result<Vec<VisionAsset>, BridgeError> {
    vision::assets(handle).await
}
/// A transfer must be closed with closeModelDownload or closeModelImport respectively.
pub async fn download_vision_asset(
    handle: String,
    operation_id: String,
    kind: String,
    source: String,
) -> Result<(), BridgeError> {
    vision::transfer(handle, operation_id, kind, source, None).await
}
pub async fn import_vision_asset(
    handle: String,
    operation_id: String,
    kind: String,
    selected_file: String,
) -> Result<(), BridgeError> {
    vision::transfer(
        handle,
        operation_id,
        kind,
        "local".into(),
        Some(selected_file),
    )
    .await
}
pub async fn review_vision(
    handle: String,
    bytes: Vec<u8>,
    question: String,
) -> Result<VisionPreview, BridgeError> {
    vision::review(handle, bytes, question).await
}
pub async fn answer_vision(
    handle: String,
    ticket: String,
    digest: String,
    bytes: Vec<u8>,
    question: String,
) -> Result<VisionReply, BridgeError> {
    vision::answer(handle, ticket, digest, bytes, question).await
}
pub async fn cancel_vision(handle: String, ticket: String) -> Result<(), BridgeError> {
    vision::cancel(handle, ticket).await
}
