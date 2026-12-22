//! Dedicated read-only grant. Money remains decimal text across the bridge.
use super::{host::BridgeError, personal_jobs::JobLogin};
use crate::host::{
    personal_jobs::{self, Purpose},
    personal_wallet,
};

#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ActivityBalance {
    pub gift: String,
    pub earned: String,
    pub purchased: String,
    pub reserved_gift: String,
    pub reserved_earned: String,
    pub reserved_purchased: String,
    pub pending_earned: String,
    pub refund_held: String,
}
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ActivityChange {
    pub bucket: String,
    pub delta: String,
}
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ActivityRefund {
    pub refund_id: String,
    pub currency: String,
    pub amount_minor: String,
    pub held_microcredits: String,
    pub state: String,
}
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WalletMovement {
    pub reference: String,
    pub recorded_unix: String,
    pub kind: String,
    pub changes: Vec<ActivityChange>,
    pub net_microcredits: String,
    pub related_reference: Option<String>,
    pub order_id: Option<String>,
    pub refund: Option<ActivityRefund>,
}
#[derive(Clone, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WalletActivityPage {
    pub scope: String,
    pub user_id: String,
    pub owner_id: String,
    pub category: String,
    pub balances: ActivityBalance,
    pub data: Vec<WalletMovement>,
    pub next_cursor: Option<String>,
}
pub async fn begin_activity_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::Activity, handle, local_certificate_pem).await
}
pub async fn confirm_activity_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::Activity, handle, pairing_handle, proof).await
}
pub async fn disconnect_activity_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::Activity, handle, pairing_handle).await
}
pub async fn read_wallet_activity(
    handle: String,
    pairing_handle: String,
    category: String,
    after: Option<String>,
) -> Result<WalletActivityPage, BridgeError> {
    personal_wallet::read(handle, pairing_handle, category, after).await
}
