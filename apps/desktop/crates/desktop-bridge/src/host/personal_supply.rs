use super::{
    account, failure,
    personal_jobs::{Purpose, get, supply_access},
};
use crate::api::{
    host::BridgeError,
    personal_supply::{
        SupplyChange, SupplyDevice, SupplyFloorUpdate, SupplyPage, SupplyRate, SupplyRates,
        SupplyWindowUpdate,
    },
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
    let settings_ok = match &device.settings {
        None => scope != Purpose::Settings,
        Some(gate) => {
            scope == Purpose::Settings
                && revision(&gate.revision, 0).is_some()
                && valid_window(&gate.zone, gate.days, gate.start_minute, gate.end_minute)
                && matches!(
                    gate.local_state.as_str(),
                    "legacy"
                        | "stale"
                        | "checking"
                        | "busy"
                        | "ready_auto"
                        | "ready_manual"
                        | "ready_continuous"
                        | "manual_wait"
                        | "user_active"
                        | "idle_unavailable"
                        | "power_unavailable"
                        | "on_battery"
                )
                && (!device.ready
                    || (gate.window_open
                        && matches!(
                            gate.local_state.as_str(),
                            "legacy" | "ready_auto" | "ready_manual" | "ready_continuous"
                        )))
        }
    };
    settings_ok
        && id(&device.node_id)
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
    let mut body = serde_json::json!({"action":change.action,"node_version":change.node_version,"expected_revision":change.expected_revision});
    if let Some(token) = change.interrupt_token.as_deref() {
        body["interrupt_token"] = serde_json::json!(token);
    }
    submit(
        handle,
        reference,
        required,
        &change.node_id,
        &change.action,
        &change.expected_revision,
        body,
    )
    .await
}

fn valid_window(zone: &str, days: i32, start: i32, end: i32) -> bool {
    if days == 0 {
        return zone == "UTC" && start == 0 && end == 0;
    }
    (1..=127).contains(&days)
        && (0..1440).contains(&start)
        && (0..=1440).contains(&end)
        && start != end
        && zone.len() <= 80
        && (zone == "UTC" || zone.contains('/'))
        && zone
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"/_+-".contains(&b))
}

pub(crate) async fn window(
    handle: &str,
    reference: &str,
    v: SupplyWindowUpdate,
) -> Result<String, BridgeError> {
    if !valid_window(&v.zone, v.days, v.start_minute, v.end_minute)
        || revision(&v.node_version, 1).is_none()
    {
        return Err(failure("SUPPLY_CHANGE_INVALID"));
    }
    let body = serde_json::json!({"action":"window","expected_revision":v.expected_revision,"node_version":v.node_version,
        "zone":v.zone,"days":v.days,"start_minute":v.start_minute,"end_minute":v.end_minute});
    submit(
        handle,
        reference,
        Purpose::Settings,
        &v.node_id,
        "window",
        &v.expected_revision,
        body,
    )
    .await
}

pub(crate) async fn floor(
    handle: &str,
    reference: &str,
    v: SupplyFloorUpdate,
) -> Result<String, BridgeError> {
    if !id(&v.price_version)
        || !id(&v.profile)
        || revision(&v.node_version, 1).is_none()
        || revision(&v.minimum_first, 0).is_none()
        || revision(&v.minimum_output, 0).is_none()
    {
        return Err(failure("SUPPLY_CHANGE_INVALID"));
    }
    let minimum = match v.modality.as_str() {
        "text" => {
            serde_json::json!({"modality":"text","input_per_1000":v.minimum_first,"output_per_1000":v.minimum_output})
        }
        "transcription" if v.minimum_output == "0" => {
            serde_json::json!({"modality":"transcription","per_minute":v.minimum_first})
        }
        _ => return Err(failure("SUPPLY_CHANGE_INVALID")),
    };
    let body = serde_json::json!({"action":"rate","expected_revision":v.expected_revision,"node_version":v.node_version,
        "price_version":v.price_version,"profile":v.profile,"minimum":minimum});
    submit(
        handle,
        reference,
        Purpose::Settings,
        &v.node_id,
        "rate",
        &v.expected_revision,
        body,
    )
    .await
}

fn valid_rate(r: &SupplyRate, kind: &str) -> bool {
    let Some([first, out, min_first, min_out]) = revision(&r.first_rate, 0)
        .zip(revision(&r.output_rate, 0))
        .zip(revision(&r.minimum_first, 0))
        .zip(revision(&r.minimum_output, 0))
        .map(|(((a, b), c), d)| [a, b, c, d])
    else {
        return false;
    };
    let meets = |gross: i64, floor: i64| {
        i128::from(gross) * (10000 - i128::from(r.fee_bps)) >= i128::from(floor) * 10000
    };
    id(&r.price_version)
        && id(&r.profile)
        && id(&r.model)
        && (0..=10000).contains(&r.fee_bps)
        && revision(&r.revision, 0).is_some()
        && (kind == "text" || (out == 0 && min_out == 0))
        && r.meets == (meets(first, min_first) && meets(out, min_out))
}

pub(crate) async fn rates(
    handle: &str,
    reference: &str,
    node: &str,
    modality: &str,
    after: Option<&str>,
) -> Result<SupplyRates, BridgeError> {
    if !id(node) || !matches!(modality, "text" | "transcription") || after.is_some_and(|v| !id(v)) {
        return Err(failure("SUPPLY_CHANGE_INVALID"));
    }
    let _permit = READS
        .try_acquire()
        .map_err(|_| failure("ACCOUNT_READ_BUSY"))?;
    let (client, auth, _) = supply_access(handle, reference, Some(Purpose::Settings)).await?;
    let (mut url, _) = account::profile()?;
    url.set_path(&format!("{PATH}/{node}/rates"));
    url.query_pairs_mut().append_pair("modality", modality);
    if let Some(v) = after {
        url.query_pairs_mut().append_pair("after", v);
    }
    let (page, _) = get::<SupplyRates>(&client, url, &auth, false).await?;
    if page.node_id != node
        || page.modality != modality
        || !id(&page.user_id)
        || !id(&page.owner_id)
        || revision(&page.node_version, 1).is_none()
        || page.data.len() > 16
        || page
            .data
            .iter()
            .any(|r| !valid_rate(r, modality) || r.price_version.as_str() <= after.unwrap_or(""))
        || page
            .data
            .windows(2)
            .any(|p| p[0].price_version >= p[1].price_version)
        || page
            .next_cursor
            .as_ref()
            .is_some_and(|v| page.data.len() != 16 || v != &page.data[15].price_version)
    {
        return Err(invalid());
    }
    supply_access(handle, reference, Some(Purpose::Settings)).await?;
    Ok(page)
}

async fn submit(
    handle: &str,
    reference: &str,
    required: Purpose,
    node: &str,
    action: &str,
    expected: &str,
    body: serde_json::Value,
) -> Result<String, BridgeError> {
    if !id(node) {
        return Err(failure("SUPPLY_CHANGE_INVALID"));
    }
    let next = revision(expected, 0)
        .and_then(|v| v.checked_add(1))
        .ok_or_else(|| failure("SUPPLY_CHANGE_INVALID"))?;
    let (client, auth, _) = supply_access(handle, reference, Some(required)).await?;
    let request = Uuid::new_v4().to_string();
    let (mut url, _) = account::profile()?;
    let suffix = if required == Purpose::Settings {
        "/settings"
    } else {
        ""
    };
    url.set_path(&format!("{PATH}/{node}{suffix}"));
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
    account::check_ledger(&response).map_err(|_| unknown())?;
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
        || receipt.node_id != node
        || receipt.action != action
        || receipt.revision != next.to_string()
    {
        return Err(unknown());
    }
    supply_access(handle, reference, Some(required))
        .await
        .map_err(|_| unknown())?;
    Ok(receipt.revision)
}

use crate::api::personal_supply::{StatementEntry, SupplyStatement};

fn valid_reference(value: &str) -> bool {
    Uuid::parse_str(value).is_ok_and(|id| {
        id.get_version_num() == 4
            && id.get_variant() == uuid::Variant::RFC4122
            && id.to_string() == value
    })
}
fn statement_category(value: &str) -> bool {
    matches!(value, "all" | "delivered" | "unsuccessful")
}
fn valid_timestamp(value: &str) -> Option<i64> {
    revision(value, 1).filter(|v| *v <= 253402300799)
}
fn valid_entry(item: &StatementEntry) -> bool {
    let Some(recorded) = valid_timestamp(&item.recorded_unix) else {
        return false;
    };
    if !valid_reference(&item.reference)
        || !matches!(item.modality.as_str(), "text" | "transcription")
        || !matches!(item.category.as_str(), "delivered" | "unsuccessful")
    {
        return false;
    }
    let no_dates = item.eligible_unix.is_none() && item.released_unix.is_none();
    match item.state.as_str() {
        "pending" | "review" | "on_hold" | "available" => {
            item.category == "delivered"
                && item.units.as_deref().and_then(|s| revision(s, 1)).is_some()
                && item.eligible_unix.as_deref().and_then(valid_timestamp) == Some(recorded + 86400)
                && (if item.state == "available" {
                    item.released_unix
                        .as_deref()
                        .and_then(valid_timestamp)
                        .is_some_and(|v| v >= recorded)
                } else {
                    item.released_unix.is_none()
                })
        }
        "cancelled" | "failed" => {
            item.category == "unsuccessful" && no_dates && item.units.as_deref() == Some("0")
        }
        "zero" => item.category == "delivered" && no_dates && item.units.as_deref() == Some("0"),
        "unconfirmed" | "reversed" => item.units.is_none() && no_dates,
        _ => false,
    }
}

fn valid_statement(page: &SupplyStatement, category: &str, after: Option<&str>) -> bool {
    let mut seen = HashSet::new();
    id(&page.user_id)
        && id(&page.owner_id)
        && page.scope == Purpose::Statement.scope()
        && page.category == category
        && !page.withdrawable
        && page.data.len() <= 16
        && [&page.available, &page.pending, &page.reserved]
            .iter()
            .all(|s| revision(s, 0).is_some())
        && page
            .next_cursor
            .as_ref()
            .is_none_or(|c| page.data.len() == 16 && c == &page.data[15].reference)
        && page.data.iter().all(|r| {
            valid_entry(r)
                && (category == "all" || category == r.category)
                && Some(r.reference.as_str()) != after
                && seen.insert(&r.reference)
        })
        && page
            .data
            .windows(2)
            .all(|w| valid_timestamp(&w[0].recorded_unix) >= valid_timestamp(&w[1].recorded_unix))
}

pub(crate) async fn statement(
    handle: &str,
    reference: &str,
    category: &str,
    after: Option<&str>,
) -> Result<SupplyStatement, BridgeError> {
    if !statement_category(category) || after.is_some_and(|cursor| !valid_reference(cursor)) {
        return Err(failure("ACCOUNT_CURSOR_INVALID"));
    }
    let _permit = READS
        .try_acquire()
        .map_err(|_| failure("ACCOUNT_READ_BUSY"))?;
    let (client, auth, _) = supply_access(handle, reference, Some(Purpose::Statement)).await?;
    let (mut url, _) = account::profile()?;
    url.set_path("/api/v1/automation/supply-statement");
    url.query_pairs_mut().append_pair("category", category);
    if let Some(after) = after {
        url.query_pairs_mut().append_pair("after", after);
    }
    let (page, _) = get::<SupplyStatement>(&client, url, &auth, false).await?;
    if !valid_statement(&page, category, after) {
        return Err(invalid());
    }
    supply_access(handle, reference, Some(Purpose::Statement)).await?;
    Ok(page)
}

#[cfg(test)]
mod statement_tests {
    use super::*;
    use serde_json::json;
    #[test]
    fn reject_widening_leaks_duplicates_and_unsafe_values() {
        let reference = Uuid::new_v4().to_string();
        let row = json!({"reference":reference,"category":"delivered","modality":"text","state":"pending",
            "recorded_unix":"1700000000","units":"9007199254740993","eligible_unix":"1700086400","released_unix":null});
        let page = json!({"user_id":"user","owner_id":"owner","category":"all","scope":"supply:statement","withdrawable":false,
            "available":"0","pending":"9007199254740993","reserved":"0","next_cursor":null,"data":[row]});
        let valid =
            |p| serde_json::from_value(p).is_ok_and(|page| valid_statement(&page, "all", None));
        assert!(valid(page.clone()));
        for (key, v) in [
            ("available", json!("01")),
            ("pending", json!(1)),
            ("reserved", json!("-1")),
            ("category", json!("delivered")),
            ("withdrawable", json!(true)),
            ("scope", json!("supply:read")),
            ("next_cursor", json!(reference)),
            ("data", json!([row, row])),
        ] {
            let mut p = page.clone();
            p[key] = v;
            assert!(!valid(p));
        }
        for (key, v) in [
            ("job_id", json!("hidden")),
            ("eligible_unix", json!("1700000001")),
            ("released_unix", json!("1700086400")),
            ("units", json!("9223372036854775808")),
            ("units", json!("0")),
            ("category", json!("unsuccessful")),
            ("state", json!("unknown")),
        ] {
            let mut p = page.clone();
            p["data"][0][key] = v;
            assert!(!valid(p));
        }
        let mut held = page.clone();
        held["data"][0]["state"] = json!("on_hold");
        assert!(valid(held.clone()));
        held["data"][0]["released_unix"] = json!("1700086900");
        assert!(!valid(held));
        let mut missing = page.clone();
        missing["data"][0]
            .as_object_mut()
            .expect("statement entry object")
            .remove("released_unix");
        assert!(!valid(missing));
        let typed = serde_json::from_value(page).expect("valid personal statement fixture");
        assert!(!valid_statement(&typed, "all", Some(&reference)));
    }
}
pub(crate) mod reviews;
pub(crate) mod sharing;
