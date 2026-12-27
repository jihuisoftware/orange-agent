//! Loopback tool plugins. No arbitrary URL, command, account credential, workspace or account handle.
use super::studio::StudioToolScope;
use super::{host::BridgeError, personal_media::AttachmentPreview};
use crate::host::extensions as ext;

#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ExtensionTool {
    pub pin: String,
    pub port: u16,
    pub server: String,
    pub version: String,
    pub protocol: String,
    pub name: String,
    pub description: String,
    pub input_schema: String,
    pub output_schema: Option<String>,
    pub read_only_hint: bool,
    pub asset_type: Option<String>,
}
#[derive(Debug, Clone)]
pub struct ExtensionPlugin {
    pub tool: ExtensionTool,
    pub revision: String,
    pub enabled: bool,
}
#[derive(Clone)]
pub struct ExtensionReview {
    pub plugin: ExtensionPlugin,
    pub id: String,
    pub digest: String,
    pub arguments: String,
    pub expires_unix: String,
    pub media: Option<AttachmentPreview>,
}
pub struct ExtensionAnswer {
    pub id: String,
    pub pin: String,
    pub revision: String,
    pub text: String,
    pub structured: Option<String>,
    pub media: Option<AttachmentPreview>,
    pub bytes: Vec<u8>,
}
/// An ephemeral, destination-specific preview. It authorizes no network call.
pub struct ExtensionComputeInput {
    pub transfer_id: String,
    pub output_id: String,
    pub destination: String,
    pub prompt: String,
    pub expires_unix: String,
}
pub async fn preview_extension_compute(
    handle: String,
    output_id: String,
    destination: String,
    task: String,
    excerpt: String,
) -> Result<ExtensionComputeInput, BridgeError> {
    ext::compute::preview(handle, output_id, destination, task, excerpt).await
}
pub async fn discard_extension_compute(
    handle: String,
    transfer_id: String,
) -> Result<(), BridgeError> {
    ext::compute::discard(handle, transfer_id).await
}
pub struct ExtensionEvent {
    pub id: String,
    pub pin: String,
    pub state: String,
    pub issued_unix: String,
}
/// Only performs initialization and tool discovery on the selected local service.
pub async fn discover_extensions(
    handle: String,
    port: u16,
) -> Result<Vec<ExtensionTool>, BridgeError> {
    ext::discover(handle, port).await
}
pub async fn install_extension(
    handle: String,
    pin: String,
) -> Result<ExtensionPlugin, BridgeError> {
    ext::install(handle, pin).await
}
/// Replace only a matching endpoint and name. The new version starts disabled.
pub async fn replace_extension(
    handle: String,
    previous_pin: String,
    previous_revision: String,
    pin: String,
) -> Result<ExtensionPlugin, BridgeError> {
    ext::replacement::replace(handle, previous_pin, previous_revision, pin).await
}
/// Verify a transient text-only tool result without invoking the tool again.
pub async fn read_extension_source(
    handle: String,
    id: String,
    pin: String,
    revision: String,
    scope: Option<StudioToolScope>,
) -> Result<String, BridgeError> {
    ext::replacement::reference(handle, id, pin, revision, scope).await
}
pub async fn list_extensions(handle: String) -> Result<Vec<ExtensionPlugin>, BridgeError> {
    ext::list(handle).await
}
pub async fn change_extension(
    handle: String,
    pin: String,
    revision: String,
    action: String,
) -> Result<(), BridgeError> {
    ext::change(handle, pin, revision, action).await
}
pub async fn review_extension_call(
    handle: String,
    pin: String,
    revision: String,
    arguments: String,
    bytes: Vec<u8>,
    scope: Option<StudioToolScope>,
) -> Result<ExtensionReview, BridgeError> {
    ext::review(handle, pin, revision, arguments, bytes, scope).await
}
pub async fn confirm_extension_call(
    handle: String,
    id: String,
    digest: String,
    scope: Option<StudioToolScope>,
) -> Result<ExtensionAnswer, BridgeError> {
    ext::confirm(handle, id, digest, scope).await
}
pub async fn discard_extension_call(handle: String, id: String) -> Result<(), BridgeError> {
    ext::discard(handle, id).await
}
pub async fn extension_history(
    handle: String,
    pin: String,
    scope: Option<StudioToolScope>,
) -> Result<Vec<ExtensionEvent>, BridgeError> {
    ext::history(handle, pin, scope).await
}
pub async fn draft_extension_input(
    handle: String,
    pin: String,
    revision: String,
    field: String,
    task: String,
    request_id: String,
    model_id: String,
    scope: Option<StudioToolScope>,
) -> Result<String, BridgeError> {
    ext::draft(
        handle, pin, revision, field, task, request_id, model_id, scope,
    )
    .await
}
pub async fn summarize_extension_output(
    handle: String,
    id: String,
    skill_digest: String,
    skill_revision: String,
    request_id: String,
    model_id: String,
    scope: Option<StudioToolScope>,
) -> Result<String, BridgeError> {
    ext::summarize(
        handle,
        id,
        skill_digest,
        skill_revision,
        request_id,
        model_id,
        scope,
    )
    .await
}

/// Ticket scopes concurrent pairing and cancellation. No session bearer leaves Rust.
pub async fn begin_extension_pairing(handle: String) -> Result<String, BridgeError> {
    ext::pairing::begin(handle).await
}
pub async fn connect_extension_session(
    handle: String,
    ticket: String,
    code: String,
) -> Result<u16, BridgeError> {
    ext::pairing::connect(handle, ticket, code).await
}
pub async fn check_extension_session(handle: String, ticket: String) -> Result<(), BridgeError> {
    ext::pairing::check(handle, ticket).await
}
/// A false result means local access ended without confirmed peer revocation.
pub async fn disconnect_extension_session(
    handle: String,
    ticket: String,
) -> Result<bool, BridgeError> {
    ext::pairing::disconnect(handle, ticket).await
}
