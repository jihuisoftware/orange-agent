//! Explicit text routes. No secret, system prompt, tool or arbitrary URL field.
use super::{host::BridgeError, owned_node::OwnedReview};
use crate::host::{chat, gateway, owned_node};

#[derive(Clone, Debug, PartialEq, Eq, serde::Serialize)]
pub struct TextRoute {
    pub id: String,
    pub location: String,
    pub protocol: String,
    pub model: String,
    pub backend: String,
    pub endpoint: String,
    pub identity: String,
    pub context_tokens: Option<u32>,
    pub max_output: u32,
    pub needs_approval: bool,
    pub permits_references: bool,
}

#[derive(Clone, Debug)]
pub struct TextReceipt {
    pub route: TextRoute,
    pub request_id: String,
    pub text: String,
    pub output_limit: u32,
    pub elapsed_ms: u32,
    pub input_tokens: Option<u32>,
    pub output_tokens: Option<u32>,
}

#[derive(Clone, Debug)]
pub struct LoopbackReview {
    pub route: TextRoute,
    pub request_id: String,
    pub question: String,
    pub output_limit: u32,
    pub expires_unix: String,
    pub digest: String,
}

/// Local metadata lookup only. Paired device reachability is not implied.
pub async fn available_text_routes(handle: String) -> Result<Vec<TextRoute>, BridgeError> {
    gateway::routes(handle).await
}
/// Local text only. This command has no authority to read a project or run shell tools.
pub async fn codex_local_turn(
    handle: String,
    request_id: String,
    model_id: String,
    protocol: String,
    output_limit: u32,
    question: String,
) -> Result<TextReceipt, BridgeError> {
    chat::codex(
        handle,
        request_id,
        model_id,
        protocol,
        output_limit,
        question,
    )
    .await
}
pub async fn routed_local_chat(
    handle: String,
    request_id: String,
    model_id: String,
    protocol: String,
    output_limit: u32,
    history: Vec<String>,
    question: String,
) -> Result<TextReceipt, BridgeError> {
    chat::routed(
        handle,
        request_id,
        model_id,
        protocol,
        output_limit,
        history,
        question,
    )
    .await
}
pub async fn review_device_chat(
    handle: String,
    peer: String,
    text: String,
    output_limit: u32,
) -> Result<OwnedReview, BridgeError> {
    owned_node::review_limited(handle, peer, text, output_limit).await
}
/// One explicit request to the operator-selected local service.
pub async fn discover_loopback_models(
    handle: String,
    port: u16,
    protocol: String,
) -> Result<Vec<TextRoute>, BridgeError> {
    gateway::discover(handle, port, protocol).await
}
pub async fn review_loopback_chat(
    handle: String,
    route_id: String,
    question: String,
    output_limit: u32,
) -> Result<LoopbackReview, BridgeError> {
    gateway::review(handle, route_id, question, output_limit).await
}
pub async fn confirm_loopback_chat(
    handle: String,
    request_id: String,
    digest: String,
) -> Result<TextReceipt, BridgeError> {
    gateway::confirm(handle, request_id, digest).await
}
pub async fn discard_loopback_chat(handle: String, request_id: String) -> Result<(), BridgeError> {
    gateway::discard(handle, request_id).await
}

/// Local Codex request, then a device-specific, one-use preview. Never submits.
pub async fn codex_device_preview(
    handle: String,
    peer: String,
    text: String,
    output_limit: u32,
) -> Result<OwnedReview, BridgeError> {
    gateway::codex_device(handle, peer, text, output_limit).await
}

/// Only a scoped catalog lookup. Upload, final quote and hold are separate.
pub async fn codex_shared_offers(
    handle: String,
    pairing_handle: String,
    draft: super::personal_order::OrderDraft,
) -> Result<Vec<super::personal_order::OrderOffer>, BridgeError> {
    gateway::codex_shared(handle, pairing_handle, draft).await
}

/// Startup diagnostic only: test the compiled helper pin and a single
/// loopback App Server request, without opening a user profile or a model.
pub async fn probe_packaged_codex() -> Result<String, BridgeError> {
    use orange_agent_adapter::Engine;
    if !cfg!(target_os = "macos") || std::env::var_os("ORANGE_CODEX_BIN").is_some() {
        return Err(crate::host::failure("ENGINE_NOT_EMBEDDED"));
    }
    let text = "Orange local installation check";
    let value = Engine::Codex.deferred_text(text).await.map_err(|e| {
        crate::host::failure(match e {
            orange_agent_adapter::AdapterError::Unavailable => "CODEX_UNAVAILABLE",
            orange_agent_adapter::AdapterError::Protocol => "CODEX_PROTOCOL",
            orange_agent_adapter::AdapterError::Timeout => "CODEX_TIMEOUT",
            _ => "CODEX_DISCONNECTED",
        })
    })?;
    if value != text {
        return Err(crate::host::failure("CODEX_PROTOCOL"));
    }
    Ok(Engine::Codex.text_profile())
}

/// Per-dialog model directory. Never stores the supplied bearer token.
pub async fn discover_external_models(
    handle: String,
    origin: String,
    protocol: String,
    key: String,
) -> Result<Vec<TextRoute>, BridgeError> {
    gateway::discover_external(handle, origin, protocol, key).await
}
pub async fn confirm_external_chat(
    handle: String,
    origin: String,
    key: String,
    request_id: String,
    digest: String,
) -> Result<TextReceipt, BridgeError> {
    gateway::send_reviewed(handle, request_id, digest, Some((origin, key))).await
}

pub async fn external_profile_scope(handle: String) -> Result<String, BridgeError> {
    crate::host::studio::provider_scope(handle).await
}

/// Preview the exact prompt for this revision. No authority to execute tools.
pub async fn review_external_work(
    handle: String,
    route_id: String,
    provider: String,
    record: String,
    revision: String,
    goal: bool,
    selection: super::studio::StudioContext,
) -> Result<LoopbackReview, BridgeError> {
    gateway::review_work(
        handle, route_id, provider, record, revision, goal, selection,
    )
    .await
}
pub async fn confirm_external_work_v2(
    handle: String,
    origin: String,
    key: String,
    request_id: String,
    digest: String,
) -> Result<TextReceipt, BridgeError> {
    gateway::submit_review(handle, request_id, digest, Some((origin, key)), true).await
}

pub async fn external_model_presets(models: Vec<String>) -> Vec<u32> {
    models.iter().map(|m| gateway::limits::preset(m)).collect()
}

/// Bind one encrypted database snapshot for a saved foreground chat.
/// This local operation never starts a model request or a catalog lookup.
pub async fn bind_saved_external_model(
    handle: String,
    provider: String,
    route: TextRoute,
    key: String,
) -> Result<(), BridgeError> {
    gateway::bind_saved_model(handle, provider, route, key).await
}
