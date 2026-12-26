//! Payer-specific test checkout. No browser callback or payment status input.
use super::{host::BridgeError, personal_jobs::JobLogin};
use crate::host::{
    personal_checkout::{self as checkout, Operation},
    personal_jobs::{self, Purpose},
};

#[derive(Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CheckoutRate {
    pub region: String,
    pub sku: String,
    pub entity_id: String,
    pub channel: String,
    pub product: String,
    pub base_usd_minor: String,
    pub fx_source: String,
    pub fx_num: String,
    pub fx_den: String,
    pub tax_minor: String,
    pub fx_fee_minor: String,
    pub starts_unix: String,
    pub expires_unix: String,
}
#[derive(Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CheckoutOffer {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub regional: Option<CheckoutRate>,
    pub offer_id: String,
    pub currency: String,
    pub amount_minor: String,
    pub microcredits: String,
}
#[derive(Clone)]
pub struct CheckoutRecord {
    pub order_id: String,
    pub offer: CheckoutOffer,
    pub state: String,
}
#[derive(Clone)]
pub struct CheckoutPage {
    pub spending_paused: bool,
    pub restricted_orders: Vec<String>,
    pub user_id: String,
    pub owner_id: String,
    pub merchant_id: String,
    pub confirmation: String,
    pub offers: Vec<CheckoutOffer>,
    pub orders: Vec<CheckoutRecord>,
    pub next_cursor: Option<String>,
}
pub struct CheckoutReply {
    pub record: CheckoutRecord,
    pub checkout_url: Option<String>,
}
pub async fn begin_checkout_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::Checkout, handle, local_certificate_pem).await
}
pub async fn confirm_checkout_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::Checkout, handle, pairing_handle, proof).await
}
pub async fn disconnect_checkout_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::Checkout, handle, pairing_handle).await
}
pub async fn read_checkout_status_catalog(
    handle: String,
    pairing_handle: String,
    after: Option<String>,
) -> Result<CheckoutPage, BridgeError> {
    checkout::catalog(handle, pairing_handle, after).await
}
pub async fn redeem_compute_card(
    handle: String,
    pairing_handle: String,
    confirmation: String,
    code: String,
) -> Result<String, BridgeError> {
    checkout::redeem(handle, pairing_handle, confirmation, code).await
}

pub async fn create_test_checkout(
    handle: String,
    pairing_handle: String,
    confirmation: String,
    offer: CheckoutOffer,
) -> Result<CheckoutRecord, BridgeError> {
    checkout::create(handle, pairing_handle, confirmation, offer).await
}
pub async fn read_unconfirmed_test_checkout(
    handle: String,
    pairing_handle: String,
) -> Result<CheckoutRecord, BridgeError> {
    checkout::recover_create(handle, pairing_handle).await
}
pub async fn read_test_checkout(
    handle: String,
    pairing_handle: String,
    order_id: String,
) -> Result<CheckoutRecord, BridgeError> {
    Ok(
        checkout::act(handle, pairing_handle, order_id, Operation::Read)
            .await?
            .record,
    )
}
pub async fn open_test_checkout(
    handle: String,
    pairing_handle: String,
    order_id: String,
) -> Result<CheckoutReply, BridgeError> {
    checkout::act(handle, pairing_handle, order_id, Operation::Open).await
}
pub async fn cancel_test_checkout(
    handle: String,
    pairing_handle: String,
    order_id: String,
) -> Result<CheckoutRecord, BridgeError> {
    Ok(
        checkout::act(handle, pairing_handle, order_id, Operation::Cancel)
            .await?
            .record,
    )
}
pub async fn reconcile_test_checkout(
    handle: String,
    pairing_handle: String,
    order_id: String,
) -> Result<CheckoutRecord, BridgeError> {
    Ok(
        checkout::act(handle, pairing_handle, order_id, Operation::Reconcile)
            .await?
            .record,
    )
}

#[derive(Clone, PartialEq, Eq, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RefundEntry {
    pub refund_id: String,
    pub order_id: String,
    pub owner_id: String,
    pub currency: String,
    pub amount_minor: String,
    pub held_microcredits: String,
    pub case_id: String,
    pub state: String,
}
#[derive(Clone, PartialEq, Eq, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RefundSnapshot {
    pub user_id: String,
    pub owner_id: String,
    pub order_id: String,
    pub currency: String,
    pub maximum_minor: String,
    pub amount_minor: String,
    pub held_microcredits: String,
    pub basis: String,
    pub disputed: bool,
    #[serde(deserialize_with = "serde::Deserialize::deserialize")]
    pub latest: Option<RefundEntry>,
}
pub async fn begin_refund_login(
    handle: String,
    local_certificate_pem: Option<String>,
) -> Result<JobLogin, BridgeError> {
    personal_jobs::begin(Purpose::Refund, handle, local_certificate_pem).await
}
pub async fn confirm_refund_login(
    handle: String,
    pairing_handle: String,
    proof: String,
) -> Result<u32, BridgeError> {
    personal_jobs::confirm(Purpose::Refund, handle, pairing_handle, proof).await
}
pub async fn disconnect_refund_login(
    handle: String,
    pairing_handle: String,
) -> Result<(), BridgeError> {
    personal_jobs::disconnect(Purpose::Refund, handle, pairing_handle).await
}
pub async fn read_test_refund(
    handle: String,
    pairing_handle: String,
    order_id: String,
    amount_minor: Option<String>,
) -> Result<RefundSnapshot, BridgeError> {
    checkout::refund::read(&handle, &pairing_handle, &order_id, amount_minor.as_deref()).await
}
pub async fn decide_test_refund(
    handle: String,
    pairing_handle: String,
    snapshot: RefundSnapshot,
    cancel: bool,
    confirmed: bool,
) -> Result<RefundEntry, BridgeError> {
    checkout::refund::decide(&handle, &pairing_handle, snapshot, cancel, confirmed).await
}
