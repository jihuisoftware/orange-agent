use super::*;
use crate::api::personal_supply::{OwnerSharing, SharingIntent, SharingRate};
use serde_json::{Value, json};
const ROUTE: &str = "/network/v1/supply";

fn uuid(v: &str) -> bool {
    Uuid::parse_str(v).is_ok_and(|s| s.get_version_num() == 4 && s.to_string() == v)
}
fn valid_rate(r: &SharingRate) -> bool {
    id(&r.node_id)
        && id(&r.price_version)
        && id(&r.model_version)
        && matches!(r.region.as_str(), "jp" | "us" | "cn" | "hk")
        && orange_protocol::valid_digest(&r.model_sha256)
        && orange_protocol::valid_digest(&r.rate_group)
        && orange_protocol::valid_digest(&r.basis)
        && account::market_fee(r.input_price == "0" && r.output_price == "0", r.fee_bps)
        && (1..=4096).contains(&r.output_limit)
        && revision(&r.input_price, 0).is_some()
        && revision(&r.output_price, 0).is_some()
}

async fn receive<T: serde::de::DeserializeOwned>(
    builder: reqwest::RequestBuilder,
    limit: usize,
) -> Result<T, BridgeError> {
    let mut response = builder.send().await.map_err(|_| unknown())?;
    match response.status().as_u16() {
        200 => {}
        401 => return Err(failure("ACCOUNT_KEY_INACTIVE")),
        403 => return Err(failure("ACCOUNT_SCOPE_DENIED")),
        409 | 422 => return Err(failure("SUPPLY_CHANGE_REFUSED")),
        _ => return Err(unknown()),
    }
    account::check_ledger(&response).map_err(|_| unknown())?;
    if response
        .headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(';').next())
        != Some("application/json")
    {
        return Err(unknown());
    }
    let mut bytes = Vec::new();
    while let Some(chunk) = response.chunk().await.map_err(|_| unknown())? {
        if chunk.len() > limit - bytes.len() {
            return Err(unknown());
        }
        bytes.extend_from_slice(&chunk);
    }
    serde_json::from_slice(&bytes).map_err(|_| unknown())
}

pub(crate) async fn read(
    handle: &str,
    reference: &str,
    after: Option<String>,
) -> Result<OwnerSharing, BridgeError> {
    let (client, auth, _) = supply_access(handle, reference, Some(Purpose::Sharing)).await?;
    let (mut url, _) = account::profile()?;
    url.set_path(ROUTE);
    if let Some(cursor) = after.as_deref() {
        if !uuid(cursor) {
            return Err(invalid());
        }
        url.query_pairs_mut().append_pair("after", cursor);
    }
    let page: OwnerSharing = receive(
        client.get(url).header(header::AUTHORIZATION, auth),
        192 * 1024,
    )
    .await?;
    if !id(&page.user_id)
        || !id(&page.owner_id)
        || page.rates.len() > 100
        || page.sources.len() > 32
        || page.observed_unix == 0
        || page.next.as_ref().is_some_and(|x| {
            page.sources.len() != 32 || page.sources.last().is_none_or(|last| x != &last.source_id)
        })
    {
        return Err(invalid());
    }
    let mut prices = HashSet::new();
    for price in &page.rates {
        if !valid_rate(price) || !prices.insert(&price.price_version) {
            return Err(invalid());
        }
    }
    let mut previous = after.as_deref();
    for s in &page.sources {
        if !uuid(&s.source_id)
            || previous.is_some_and(|id| s.source_id.as_str() <= id)
            || !id(&s.node_id)
            || s.jobs_left > 100000
            || s.ends_unix == 0
            || s.price_version.as_deref().is_some_and(|p| !id(p))
            || s.peak_price.as_deref().is_some_and(|v| {
                s.free || !id(v) || s.price_version.as_deref().is_none_or(|p| p == v)
            })
            || revision(&s.amount_left, 0).is_none_or(|n| n > 1_000_000_000_000)
            || (s.free && (s.price_version.is_none() || s.amount_left != "0"))
            || !match s.source.as_str() {
                "friend_grant" => s
                    .buyer
                    .as_deref()
                    .is_some_and(|v| id(v) && v != page.owner_id),
                "public_listing" => s.buyer.is_none(),
                _ => false,
            }
        {
            return Err(invalid());
        }
        previous = Some(&s.source_id);
    }
    supply_access(handle, reference, Some(Purpose::Sharing)).await?;
    Ok(page)
}

fn payload(i: &SharingIntent) -> Result<Value, BridgeError> {
    if !i.confirmed || !id(&i.user_id) || !id(&i.owner_id) || !id(&i.node_id) {
        return Err(invalid());
    }
    let mut operation = json!({"action":i.action});
    match i.action.as_str() {
        "grant" | "publish" => {
            let rate = i.rate.as_ref().ok_or_else(invalid)?;
            let credits = revision(&i.max_credits, 0).ok_or_else(invalid)?;
            if i.source_id.is_some()
                || !valid_rate(rate)
                || rate.node_id != i.node_id
                || i.ends_unix == 0
                || !(1..=100000).contains(&i.max_jobs)
                || credits > 1_000_000_000_000
                || i.approve_free != (rate.input_price == "0" && rate.output_price == "0")
                || i.approve_free != (credits == 0)
            {
                return Err(invalid());
            }
            if let Some(peak) = &i.peak_rate
                && (i.approve_free
                    || !valid_rate(peak)
                    || peak.rate_group != rate.rate_group
                    || peak.price_version == rate.price_version
                    || peak.node_id != rate.node_id
                    || peak.model_version != rate.model_version
                    || peak.model_sha256 != rate.model_sha256
                    || peak.region != rate.region
                    || peak.output_limit != rate.output_limit
                    || peak.fee_bps != rate.fee_bps
                    || revision(&peak.input_price, 0) < revision(&rate.input_price, 0)
                    || revision(&peak.output_price, 0) < revision(&rate.output_price, 0)
                    || (peak.input_price == rate.input_price
                        && peak.output_price == rate.output_price))
            {
                return Err(invalid());
            }
            match (&i.buyer, i.action.as_str()) {
                (Some(buyer), "grant") if id(buyer) && buyer != &i.owner_id => {
                    operation["buyer"] = json!(buyer)
                }
                (None, "publish") => {}
                _ => return Err(invalid()),
            }
            operation["terms"] = json!({"rate":rate,
                "approve_free":i.approve_free,"max_credits":i.max_credits,"max_jobs":i.max_jobs,"ends_unix":i.ends_unix});
            if let Some(peak) = &i.peak_rate {
                operation["terms"]["peak_rate"] = json!(peak);
            }
        }
        "withdraw" | "unlist" => {
            if i.buyer.is_some()
                || i.rate.is_some()
                || i.peak_rate.is_some()
                || i.max_jobs != 0
                || i.max_credits != "0"
                || i.approve_free
                || i.ends_unix != 0
            {
                return Err(invalid());
            }
            operation["source_id"] = json!(
                i.source_id
                    .as_deref()
                    .filter(|v| uuid(v))
                    .ok_or_else(invalid)?
            );
        }
        _ => return Err(invalid()),
    }
    Ok(
        json!({"confirmed":true,"user_id":i.user_id,"owner_id":i.owner_id,"node_id":i.node_id,"operation":operation}),
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Receipt {
    user_id: String,
    owner_id: String,
    request_id: String,
    action: String,
    source_id: String,
}
pub(crate) async fn change(
    handle: &str,
    reference: &str,
    i: SharingIntent,
) -> Result<String, BridgeError> {
    let input = payload(&i)?;
    let (client, auth, _) = supply_access(handle, reference, Some(Purpose::Sharing)).await?;
    let (mut url, _) = account::profile()?;
    url.set_path(ROUTE);
    let key = Uuid::new_v4().to_string();
    let receipt: Receipt = receive(
        client
            .post(url)
            .header(header::AUTHORIZATION, auth)
            .header(header::CONTENT_TYPE, "application/json")
            .header("idempotency-key", &key)
            .body(serde_json::to_vec(&input).map_err(|_| invalid())?),
        4096,
    )
    .await?;
    if receipt.user_id != i.user_id
        || receipt.owner_id != i.owner_id
        || receipt.request_id != key
        || receipt.action != i.action
        || !uuid(&receipt.source_id)
        || i.source_id.is_some_and(|id| id != receipt.source_id)
    {
        return Err(unknown());
    }
    supply_access(handle, reference, Some(Purpose::Sharing))
        .await
        .map_err(|_| unknown())?;
    Ok(receipt.source_id)
}
