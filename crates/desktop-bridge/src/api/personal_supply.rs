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
}
fn purpose(authorization: SupplyAuthorization) -> Purpose {
    match authorization {
        SupplyAuthorization::Read => Purpose::Status,
        SupplyAuthorization::Manage => Purpose::Control,
        SupplyAuthorization::Interrupt => Purpose::Interrupt,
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
