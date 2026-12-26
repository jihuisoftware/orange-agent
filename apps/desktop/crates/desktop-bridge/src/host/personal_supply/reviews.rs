//! Scope-specific HTTP client. Never treat a missing response as permission to replay.
use super::*;
use crate::api::personal_supply::{DeliveryEvidence, DeliveryPosition, DeliveryReviewPage};
use sha2::{Digest, Sha256};
const ROUTE: &str = "/api/v1/automation/delivery-reviews";

fn validate(v: &DeliveryEvidence) -> Result<(), BridgeError> {
    let amount = |value: &str| revision(value, 0).map(|n| n as u128).ok_or_else(invalid);
    let units = |count: &str, rate: &str| -> Result<u128, BridgeError> {
        Ok((amount(count)? * amount(rate)?).div_ceil(1000))
    };
    let expected =
        units(&v.input_units, &v.input_price)? + units(&v.output_units, &v.output_price)?;
    let billed = amount(&v.charge)?;
    let split = amount(&v.provider_pending)? + amount(&v.platform_fee)?;
    let maximum = amount(&v.maximum)?;
    let timestamp = |s: &str| revision(s, 0).is_some_and(|n| n <= 253402300799);
    if !valid_reference(&v.ticket)
        || !id(&v.price_version)
        || !timestamp(&v.opened)
        || !matches!(v.party.as_str(), "supplier" | "requester")
        || !matches!(v.category.as_str(), "quality" | "delivery" | "charge")
        || v.answered.as_deref().is_some_and(|s| !timestamp(s))
        || v.decided.as_deref().is_some_and(|s| !timestamp(s))
        || v.answered.is_some() != v.supplier_position.is_some()
        || v.decided.is_some() != v.requester_position.is_some()
        || v.supplier_position
            .as_deref()
            .is_some_and(|s| !matches!(s, "acknowledge_issue" | "stand_by_delivery"))
        || (v.verified && (expected != billed || billed > maximum || split != billed))
    {
        return Err(invalid());
    }
    let answered = v.supplier_position.is_some();
    let valid_state = match (v.state.as_str(), v.requester_position.as_deref()) {
        ("awaiting_supplier", None) => !answered,
        ("answered", None) => answered,
        ("contested" | "withdrawn", Some("contest")) => answered,
        ("resolved", Some("agree")) => answered && v.verified,
        ("withdrawn", None) => true,
        _ => false,
    };
    let mut raw = serde_json::to_value(v).map_err(|_| invalid())?;
    raw.as_object_mut().ok_or_else(invalid)?.remove("basis");
    raw.sort_all_objects();
    let mut h = Sha256::new();
    h.update(b"personal.delivery-review.v1\0");
    h.update(serde_json::to_vec(&raw).map_err(|_| invalid())?);
    if !valid_state || hex::encode(h.finalize()) != v.basis {
        return Err(invalid());
    }
    Ok(())
}
pub(crate) async fn list(
    handle: &str,
    reference: &str,
    after: Option<&str>,
) -> Result<DeliveryReviewPage, BridgeError> {
    if after.is_some_and(|s| !valid_reference(s)) {
        return Err(invalid());
    }
    let _permit = READS
        .try_acquire()
        .map_err(|_| failure("ACCOUNT_READ_BUSY"))?;
    let (client, auth, _) = supply_access(handle, reference, Some(Purpose::Review)).await?;
    let (mut url, _) = account::profile()?;
    url.set_path(ROUTE);
    if let Some(id) = after {
        url.query_pairs_mut().append_pair("after", id);
    }
    let (page, _) = get::<DeliveryReviewPage>(&client, url, &auth, false).await?;
    if page.version != 1
        || page.scope != "delivery:review"
        || !id(&page.user_id)
        || !id(&page.owner_id)
        || page.items.len() > 12
        || page.next.as_ref().is_some_and(|s| {
            page.items.len() != 12 || page.items.last().is_none_or(|v| &v.ticket != s)
        })
    {
        return Err(invalid());
    }
    let mut seen = HashSet::new();
    for item in &page.items {
        if after == Some(item.ticket.as_str()) || !seen.insert(&item.ticket) {
            return Err(invalid());
        }
        validate(item)?;
    }
    supply_access(handle, reference, Some(Purpose::Review)).await?;
    Ok(page)
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ResultPage {
    version: u32,
    item: DeliveryEvidence,
}
pub(crate) async fn submit(
    handle: &str,
    reference: &str,
    d: DeliveryPosition,
) -> Result<DeliveryEvidence, BridgeError> {
    if !d.confirmed
        || !valid_reference(&d.ticket)
        || !orange_protocol::valid_digest(&d.basis)
        || !matches!(
            d.position.as_str(),
            "acknowledge_issue" | "stand_by_delivery" | "agree" | "contest"
        )
    {
        return Err(invalid());
    }
    let (client, auth, _) = supply_access(handle, reference, Some(Purpose::Review)).await?;
    let (mut url, _) = account::profile()?;
    url.set_path(ROUTE);
    let mut r = client
        .post(url)
        .header(header::AUTHORIZATION, auth)
        .header(header::CONTENT_TYPE, "application/json")
        .header("idempotency-key", &d.ticket)
        .body(serde_json::to_vec(&d).map_err(|_| invalid())?)
        .send()
        .await
        .map_err(|_| unknown())?;
    match r.status().as_u16() {
        200 => (),
        401 => return Err(failure("ACCOUNT_KEY_INACTIVE")),
        403 => return Err(failure("ACCOUNT_SCOPE_DENIED")),
        404 | 409 | 422 => return Err(failure("SUPPLY_CHANGE_REFUSED")),
        _ => return Err(unknown()),
    }
    account::check_ledger(&r).map_err(|_| unknown())?;
    if r.headers()
        .get(header::CONTENT_TYPE)
        .and_then(|h| h.to_str().ok())
        .and_then(|s| s.split(';').next())
        != Some("application/json")
    {
        return Err(unknown());
    }
    let mut buf = Vec::new();
    while let Some(chunk) = r.chunk().await.map_err(|_| unknown())? {
        if chunk.len() > 4096 - buf.len() {
            return Err(unknown());
        }
        buf.extend_from_slice(&chunk);
    }
    let body: ResultPage = serde_json::from_slice(&buf).map_err(|_| unknown())?;
    let v = body.item;
    let position = if v.party == "supplier" {
        &v.supplier_position
    } else {
        &v.requester_position
    };
    if body.version != 1
        || validate(&v).is_err()
        || v.ticket != d.ticket
        || position.as_ref() != Some(&d.position)
    {
        return Err(unknown());
    }
    supply_access(handle, reference, Some(Purpose::Review))
        .await
        .map_err(|_| unknown())?;
    Ok(v)
}
