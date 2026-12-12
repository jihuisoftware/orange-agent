use super::{
    account, failure,
    personal_jobs::{Purpose, get, supply_access},
};
use crate::api::{
    host::BridgeError,
    personal_supply::{SupplyChange, SupplyDevice, SupplyPage},
};
use reqwest::header;
use serde::Deserialize;
use std::collections::HashSet;
use uuid::Uuid;

const PATH: &str = "/api/v1/automation/supply";
static READS: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(3);
fn id(v: &str) -> bool {
    orange_protocol::valid_id(v) && !matches!(v, "." | "..")
}
fn revision(v: &str, minimum: i64) -> Option<i64> {
    v.parse::<i64>()
        .ok()
        .filter(|n| *n >= minimum && n.to_string() == v)
}
fn invalid() -> BridgeError {
    failure("SUPPLY_RESPONSE_INVALID")
}
fn unknown() -> BridgeError {
    failure("SUPPLY_CHANGE_UNCONFIRMED")
}

fn device_valid(device: &SupplyDevice, scope: Purpose) -> bool {
    let base =
        device.node_state == "online" && device.connection == "live" && device.occupancy == "idle";
    id(&device.node_id)
        && id(&device.region)
        && revision(&device.revision, 0).is_some()
        && revision(&device.node_version, 1).is_some()
        && matches!(
            device.node_state.as_str(),
            "pending" | "online" | "offline" | "draining" | "quarantined" | "revoked"
        )
        && matches!(
            device.connection.as_str(),
            "unseen" | "live" | "untrusted" | "expired"
        )
        && matches!(
            device.occupancy.as_str(),
            "idle" | "offered" | "running" | "unknown" | "stopping"
        )
        && matches!(device.mode.as_str(), "enabled" | "paused" | "draining")
        && (!device.ready || (base && device.mode == "enabled"))
        && (!device.can_resume || (base && device.mode != "enabled" && scope == Purpose::Control))
        && device.interrupt_token.as_deref().is_none_or(|token| {
            scope == Purpose::Interrupt
                && device.occupancy == "running"
                && orange_protocol::valid_digest(token)
        })
        && (device.occupancy != "stopping" || scope == Purpose::Interrupt)
        && (!matches!(
            device.occupancy.as_str(),
            "offered" | "running" | "stopping"
        ) || (device.connection == "live" && device.node_state == "online"))
}
pub(crate) async fn read(
    handle: &str,
    reference: &str,
    after: Option<&str>,
) -> Result<SupplyPage, BridgeError> {
    let _permit = READS
        .try_acquire()
        .map_err(|_| failure("ACCOUNT_READ_BUSY"))?;
    let (client, auth, scope) = supply_access(handle, reference, None).await?;
    let (mut url, _) = account::profile()?;
    url.set_path(PATH);
    if let Some(cursor) = after {
        if !id(cursor) {
            return Err(failure("ACCOUNT_CURSOR_INVALID"));
        }
        url.query_pairs_mut().append_pair("after", cursor);
    }
    let (page, _) = get::<SupplyPage>(&client, url, &auth, false).await?;
    let mut seen = HashSet::new();
    if !id(&page.user_id)
        || !id(&page.owner_id)
        || page.scope != scope.scope()
        || page.data.len() > 16
        || page.next_cursor.as_ref().is_some_and(|cursor| {
            page.data.len() != 16 || page.data.last().map(|d| &d.node_id) != Some(cursor)
        })
        || page.data.iter().any(|device| {
            !device_valid(device, scope)
                || Some(device.node_id.as_str()) == after
                || !seen.insert(&device.node_id)
        })
    {
        return Err(invalid());
    }
    supply_access(handle, reference, None).await?;
    Ok(page)
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Receipt {
    request_id: String,
    node_id: String,
    action: String,
    revision: String,
}

pub(crate) async fn change(
    handle: &str,
    reference: &str,
    change: SupplyChange,
) -> Result<String, BridgeError> {
    let required = match (change.action.as_str(), change.interrupt_token.as_deref()) {
        ("interrupt", Some(token)) if orange_protocol::valid_digest(token) => Purpose::Interrupt,
        ("pause" | "drain" | "resume", None) => Purpose::Control,
        _ => return Err(failure("SUPPLY_CHANGE_INVALID")),
    };
    if !id(&change.node_id) || revision(&change.node_version, 1).is_none() {
        return Err(failure("SUPPLY_CHANGE_INVALID"));
    }
    let next = revision(&change.expected_revision, 0)
        .and_then(|v| v.checked_add(1))
        .ok_or_else(|| failure("SUPPLY_CHANGE_INVALID"))?;
    let (client, auth, _) = supply_access(handle, reference, Some(required)).await?;
    let request = Uuid::new_v4().to_string();
    let (mut url, _) = account::profile()?;
    url.set_path(&format!("{PATH}/{}", change.node_id));
    let mut body = serde_json::json!({"action":change.action,"node_version":change.node_version,"expected_revision":change.expected_revision});
    if let Some(token) = change.interrupt_token.as_deref() {
        body["interrupt_token"] = serde_json::json!(token);
    }
    let mut response = client
        .put(url)
        .header(header::AUTHORIZATION, auth)
        .header(header::CONTENT_TYPE, "application/json")
        .header("idempotency-key", &request)
        .body(body.to_string())
        .send()
        .await
        .map_err(|_| unknown())?;
    if response.status().as_u16() != 200 {
        return Err(match response.status().as_u16() {
            401 => failure("ACCOUNT_KEY_INACTIVE"),
            403 => failure("ACCOUNT_SCOPE_DENIED"),
            404 | 409 | 422 => failure("SUPPLY_CHANGE_REFUSED"),
            _ => unknown(),
        });
    }
    if response
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|h| h.to_str().ok())
        .and_then(|s| s.split(';').next())
        != Some("application/json")
    {
        return Err(unknown());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| unknown())? {
        if chunk.len() > 1024 - bytes.len() {
            return Err(unknown());
        }
        bytes.extend_from_slice(&chunk);
    }
    let receipt: Receipt = serde_json::from_slice(&bytes).map_err(|_| unknown())?;
    if receipt.request_id != request
        || receipt.node_id != change.node_id
        || receipt.action != change.action
        || receipt.revision != next.to_string()
    {
        return Err(unknown());
    }
    supply_access(handle, reference, Some(required))
        .await
        .map_err(|_| unknown())?;
    Ok(receipt.revision)
}
