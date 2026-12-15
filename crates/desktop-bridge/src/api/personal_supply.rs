//! Personal supply has dedicated, purpose-bound credentials. No authority is
//! inferred from a local model process, a wallet, or a supplier's earnings.
use super::{host::BridgeError, personal_jobs::JobLogin};
use crate::host::{
    personal_jobs::{self, Purpose},
    personal_supply,
};

#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SupplyDevice {
    pub node_id: String,
    pub region: String,
    pub node_state: String,
    pub connection: String,
    pub occupancy: String,
    pub mode: String,
    pub revision: String,
    pub node_version: String,
    pub ready: bool,
    pub can_resume: bool,
    pub settings: Option<SupplySettings>,
    pub interrupt_token: Option<String>,
}
#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SupplyPage {
    pub user_id: String,
    pub owner_id: String,
    pub scope: String,
    pub data: Vec<SupplyDevice>,
    pub next_cursor: Option<String>,
}
#[derive(Clone, Debug)]
pub struct SupplyChange {
    pub node_id: String,
    pub node_version: String,
    pub expected_revision: String,
    pub action: String,
    pub interrupt_token: Option<String>,
}
#[derive(Clone, Copy, Debug)]
pub enum SupplyAuthorization {
    Read,
    Manage,
    Interrupt,
    Settings,
    Statement,
    Review,
}
fn purpose(authorization: SupplyAuthorization) -> Purpose {
    match authorization {
        SupplyAuthorization::Read => Purpose::Status,
        SupplyAuthorization::Manage => Purpose::Control,
        SupplyAuthorization::Interrupt => Purpose::Interrupt,
        SupplyAuthorization::Settings => Purpose::Settings,
        SupplyAuthorization::Review => Purpose::Review,
        SupplyAuthorization::Statement => Purpose::Statement,
    }
}

pub async fn begin_supply_login(
    handle: String,
    authorization: SupplyAuthorization,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(purpose(authorization), handle, local_certificate_pem).await
}
pub async fn confirm_supply_login(
    handle: String,
    authorization: SupplyAuthorization,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(purpose(authorization), handle, pairing_handle, proof).await
}
pub async fn disconnect_supply_login(
    handle: String,
    authorization: SupplyAuthorization,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(purpose(authorization), handle, pairing_handle).await
}
pub async fn read_personal_supply(
    handle: String,
    pairing_handle: String,
    after: Option<String>,
) -> Result<SupplyPage, BridgeError> {
    personal_supply::read(&handle, &pairing_handle, after.as_deref()).await
}
pub async fn change_personal_supply(
    handle: String,
    pairing_handle: String,
    change: SupplyChange,
) -> Result<String, BridgeError> {
    personal_supply::change(&handle, &pairing_handle, change).await
}

#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SupplySettings {
    pub local_state: String,
    pub window_open: bool,
    pub zone: String,
    pub days: i32,
    pub start_minute: i32,
    pub end_minute: i32,
    pub revision: String,
}

#[derive(Clone, Debug)]
pub struct SupplyWindowUpdate {
    pub node_id: String,
    pub node_version: String,
    pub expected_revision: String,
    pub zone: String,
    pub days: i32,
    pub start_minute: i32,
    pub end_minute: i32,
}

#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SupplyRate {
    pub price_version: String,
    pub profile: String,
    pub model: String,
    pub revision: String,
    pub fee_bps: i32,
    pub first_rate: String,
    pub output_rate: String,
    pub minimum_first: String,
    pub minimum_output: String,
    pub meets: bool,
}

#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SupplyRates {
    pub node_id: String,
    pub node_version: String,
    pub user_id: String,
    pub owner_id: String,
    pub modality: String,
    pub data: Vec<SupplyRate>,
    pub next_cursor: Option<String>,
}

#[derive(Clone, Debug)]
pub struct SupplyFloorUpdate {
    pub node_id: String,
    pub node_version: String,
    pub expected_revision: String,
    pub price_version: String,
    pub profile: String,
    pub modality: String,
    pub minimum_first: String,
    pub minimum_output: String,
}

pub async fn read_supply_rates(
    handle: String,
    pairing_handle: String,
    node_id: String,
    modality: String,
    after: Option<String>,
) -> Result<SupplyRates, BridgeError> {
    personal_supply::rates(
        &handle,
        &pairing_handle,
        &node_id,
        &modality,
        after.as_deref(),
    )
    .await
}
pub async fn update_supply_window(
    handle: String,
    pairing_handle: String,
    change: SupplyWindowUpdate,
) -> Result<String, BridgeError> {
    personal_supply::window(&handle, &pairing_handle, change).await
}
pub async fn update_supply_floor(
    handle: String,
    pairing_handle: String,
    change: SupplyFloorUpdate,
) -> Result<String, BridgeError> {
    personal_supply::floor(&handle, &pairing_handle, change).await
}

#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct StatementEntry {
    pub reference: String,
    pub category: String,
    pub modality: String,
    pub state: String,
    pub recorded_unix: String,
    #[serde(deserialize_with = "serde::Deserialize::deserialize")]
    pub units: Option<String>,
    #[serde(deserialize_with = "serde::Deserialize::deserialize")]
    pub eligible_unix: Option<String>,
    #[serde(deserialize_with = "serde::Deserialize::deserialize")]
    pub released_unix: Option<String>,
}
#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SupplyStatement {
    pub user_id: String,
    pub owner_id: String,
    pub scope: String,
    pub category: String,
    pub withdrawable: bool,
    pub available: String,
    pub reserved: String,
    pub pending: String,
    pub data: Vec<StatementEntry>,
    #[serde(deserialize_with = "serde::Deserialize::deserialize")]
    pub next_cursor: Option<String>,
}
pub async fn read_supply_statement(
    handle: String,
    pairing_handle: String,
    category: String,
    after: Option<String>,
) -> Result<SupplyStatement, BridgeError> {
    personal_supply::statement(&handle, &pairing_handle, &category, after.as_deref()).await
}

#[derive(Clone, Debug, serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
pub struct DeliveryEvidence {
    pub ticket: String,
    pub basis: String,
    pub party: String,
    pub category: String,
    pub state: String,
    pub opened: String,
    pub input_units: String,
    pub output_units: String,
    pub input_price: String,
    pub output_price: String,
    pub maximum: String,
    pub charge: String,
    pub provider_pending: String,
    pub platform_fee: String,
    pub price_version: String,
    pub verified: bool,
    pub supplier_position: Option<String>,
    pub requester_position: Option<String>,
    pub answered: Option<String>,
    pub decided: Option<String>,
}
#[derive(Clone, Debug, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DeliveryReviewPage {
    pub version: u32,
    pub scope: String,
    pub user_id: String,
    pub owner_id: String,
    pub items: Vec<DeliveryEvidence>,
    pub next: Option<String>,
}
#[derive(serde::Serialize)]
pub struct DeliveryPosition {
    pub ticket: String,
    pub basis: String,
    pub position: String,
    pub confirmed: bool,
}
pub async fn read_delivery_reviews(
    handle: String,
    pairing_handle: String,
    after: Option<String>,
) -> Result<DeliveryReviewPage, BridgeError> {
    personal_supply::reviews::list(&handle, &pairing_handle, after.as_deref()).await
}
pub async fn submit_delivery_position(
    handle: String,
    pairing_handle: String,
    decision: DeliveryPosition,
) -> Result<DeliveryEvidence, BridgeError> {
    personal_supply::reviews::submit(&handle, &pairing_handle, decision).await
}
