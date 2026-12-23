//! Single-message, explicitly approved personal text orders.
use super::{host::BridgeError, personal_jobs::JobLogin};
use crate::host::{
    personal_jobs::{self, Purpose},
    personal_order as orders,
};

#[derive(Clone)]
pub struct OrderBudget {
    pub id: String,
    pub label: String,
    pub remaining: String,
}
#[derive(Clone)]
pub struct OrderReference {
    pub invocation_id: String,
    pub job_id: Option<String>,
}
pub struct OrderHistoryPage {
    pub rows: Vec<OrderReference>,
    pub next_before: Option<String>,
}
#[derive(Clone)]
pub struct OrderContext {
    pub user_id: String,
    pub owner_id: String,
    pub budgets: Vec<OrderBudget>,
    pub next_cursor: Option<String>,
    pub recent: Vec<OrderReference>,
}
#[derive(Clone)]
pub struct OrderModel {
    pub network_enabled: Option<bool>,
    pub model_version: String,
    pub model_sha256: String,
    pub repository: String,
    pub context_tokens: u32,
}
#[derive(Clone)]
pub struct OrderOffer {
    pub source: Option<String>,
    pub provider_alias: Option<String>,
    pub estimated_ms: Option<u32>,
    pub selection_id: String,
    pub node_id: String,
    pub price_version: String,
    pub model_version: String,
    pub region: String,
    pub input_price: String,
    pub output_price: String,
    pub output_limit: String,
    pub fee_bps: u16,
    pub minimum_hold: String,
}
pub struct OrderDraft {
    pub additional_regions: Option<Vec<String>>,
    pub preference: Option<String>,
    pub network_scope: Option<String>,
    pub extension_transfer: Option<String>,
    pub selection_id: Option<String>,
    pub user_id: String,
    pub owner_id: String,
    pub budget_id: String,
    pub model_version: String,
    pub model_sha256: String,
    pub region: String,
    pub prompt: String,
    pub output_limit: u32,
    pub ceiling: String,
    pub consent_to_upload: bool,
}
#[derive(Clone)]
pub struct OrderQuote {
    pub price_version: String,
    pub confirmation: String,
    pub invocation_id: String,
    pub user_id: String,
    pub owner_id: String,
    pub budget_id: String,
    pub remaining: String,
    pub model_version: String,
    pub region: String,
    pub node_id: String,
    pub input_units: String,
    pub output_limit: String,
    pub input_price: String,
    pub output_price: String,
    pub maximum: String,
    pub gift: String,
    pub earned: String,
    pub purchased: String,
    pub remaining_seconds: u32,
}
#[derive(Clone)]
pub struct OrderReceipt {
    pub invocation_id: String,
    pub job_id: String,
    pub reserved: String,
    pub charge: Option<String>,
    pub execution: String,
    pub settlement: String,
}
pub async fn begin_order_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::Order, handle, local_certificate_pem).await
}
pub async fn confirm_order_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::Order, handle, pairing_handle, proof).await
}
pub async fn disconnect_order_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::Order, handle, pairing_handle).await
}
/// Verify the active account and read only its local order references.
/// The search value and cursor never leave the desktop.
pub async fn browse_order_history(
    handle: String,
    pairing_handle: String,
    query: String,
    unconfirmed: bool,
    before: Option<String>,
) -> Result<OrderHistoryPage, BridgeError> {
    orders::history(handle, pairing_handle, query, unconfirmed, before).await
}

pub async fn read_order_context(
    handle: String,
    pairing_handle: String,
    after: Option<String>,
) -> Result<OrderContext, BridgeError> {
    orders::context(handle, pairing_handle, after).await
}
/// User-approved first personal budget. Never uploads a prompt or places an order.
pub async fn create_first_order_budget(
    handle: String,
    pairing_handle: String,
    user_id: String,
    owner_id: String,
    limit: String,
    confirmed: bool,
) -> Result<(), BridgeError> {
    orders::first_budget(handle, pairing_handle, user_id, owner_id, limit, confirmed).await
}

pub async fn list_order_models_v2(
    handle: String,
    pairing_handle: String,
) -> Result<Vec<OrderModel>, BridgeError> {
    orders::models(handle, pairing_handle).await
}
pub async fn discover_scoped_text_offers(
    handle: String,
    pairing_handle: String,
    draft: OrderDraft,
) -> Result<Vec<OrderOffer>, BridgeError> {
    orders::discover(handle, pairing_handle, draft).await
}
pub async fn prepare_scoped_text_order(
    handle: String,
    pairing_handle: String,
    draft: OrderDraft,
) -> Result<OrderQuote, BridgeError> {
    orders::prepare(handle, pairing_handle, draft).await
}
pub async fn discard_text_quote(handle: String, pairing_handle: String) -> Result<(), BridgeError> {
    orders::discard(handle, pairing_handle).await
}
pub async fn submit_text_order(
    handle: String,
    pairing_handle: String,
    confirmation: String,
    consent_to_hold: bool,
) -> Result<OrderReceipt, BridgeError> {
    orders::submit(handle, pairing_handle, confirmation, consent_to_hold).await
}
pub async fn recover_text_order(
    handle: String,
    pairing_handle: String,
    invocation_id: String,
) -> Result<OrderReceipt, BridgeError> {
    orders::recover(handle, pairing_handle, invocation_id).await
}

/// Advisory snapshot only. Does not confer permission to upload or place an order.
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharingRoute {
    pub source: String,
    pub provider_alias: String,
    pub free: bool,
    pub region: String,
    pub ends_unix: String,
    pub jobs_left: u32,
    pub amount_left: String,
    pub held: String,
    pub spent: String,
    pub eligible: bool,
}
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SharingStatus {
    pub sandbox_funds: bool,
    pub version: u32,
    pub user_id: String,
    pub owner_id: String,
    pub mode: String,
    pub routes: Vec<SharingRoute>,
}
pub async fn read_sharing_status_v2(
    handle: String,
    pairing_handle: String,
) -> Result<SharingStatus, BridgeError> {
    orders::sharing(handle, pairing_handle).await
}

#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MeteredBill {
    pub input_units: String,
    pub output_units: String,
    pub input_price: String,
    pub output_price: String,
    pub maximum: String,
    pub charge: String,
    pub platform_fee: String,
    pub provider_pending: String,
    pub price_version: String,
    pub node_id: String,
    pub result_available: bool,
}
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReviewTicket {
    pub ticket: String,
    pub category: String,
    pub status: String,
}
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeliveryAssessment {
    #[serde(skip)]
    pub route_verified: Option<bool>,
    pub version: u32,
    pub user_id: String,
    pub owner_id: String,
    pub job_id: String,
    pub invocation_id: String,
    pub evidence: MeteredBill,
    pub verified: bool,
    pub review: Option<ReviewTicket>,
}
#[derive(serde::Serialize)]
pub struct DeliveryDecision {
    pub job_id: String,
    pub action: String,
    pub ticket: Option<String>,
    pub confirmed: bool,
}
pub async fn delivery_assessment(
    handle: String,
    pairing_handle: String,
    invocation_id: String,
    job_id: String,
    decision: Option<DeliveryDecision>,
) -> Result<DeliveryAssessment, BridgeError> {
    orders::assessment(handle, pairing_handle, invocation_id, job_id, decision).await
}
