//! A purchase bearer never authorizes a refund. Read the original lot again
//! before a decision and send a single bounded request. Never replay a write.
use super::super::personal_jobs::refund_access;
use super::*;

fn endpoint_for(order: &str) -> Result<Url> {
    if !order_id(order) {
        return Err(invalid());
    }
    let (mut url, _) = account::profile()?;
    url.set_path(&format!("/api/v1/automation/test-refunds/{order}"));
    Ok(url)
}
async fn receive<T: DeserializeOwned>(request: RequestBuilder, expected: u16) -> Result<T> {
    let uncertain = || failure("REFUND_UNCONFIRMED");
    let mut r = request.send().await.map_err(|_| uncertain())?;
    match r.status().as_u16() {
        code if code == expected => {}
        401 | 403 | 404 => return Err(stale()),
        409 | 422 => return Err(failure("REFUND_CHANGED")),
        _ => return Err(uncertain()),
    }
    if r.headers()
        .get(header::CONTENT_TYPE)
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.split(';').next())
        != Some("application/json")
    {
        return Err(uncertain());
    }
    let mut raw = vec![];
    while let Some(data) = r.chunk().await.map_err(|_| uncertain())? {
        if data.len() > 4096 - raw.len() {
            return Err(uncertain());
        }
        raw.extend_from_slice(&data);
    }
    serde_json::from_slice(&raw).map_err(|_| uncertain())
}
fn valid_entry(r: &RefundEntry, order: &str, owner: &str, currency: &str) -> bool {
    r.order_id == order
        && r.owner_id == owner
        && r.currency == currency
        && order_id(&r.refund_id)
        && order_id(&r.case_id)
        && amount(&r.amount_minor, 99999999)
        && amount(&r.held_microcredits, i64::MAX)
        && matches!(
            r.state.as_str(),
            "held"
                | "authorized"
                | "approval_lost"
                | "dispatching"
                | "unknown"
                | "pending"
                | "succeeded"
                | "failed"
                | "cancelled"
                | "review_required"
        )
}
pub(crate) async fn read(
    handle: &str,
    reference: &str,
    order: &str,
    requested: Option<&str>,
) -> Result<RefundSnapshot> {
    let (client, auth) = refund_access(handle, reference).await?;
    let mut url = endpoint_for(order)?;
    if let Some(raw) = requested {
        if !amount(raw, 99999999) {
            return Err(invalid());
        }
        url.query_pairs_mut().append_pair("amount_minor", raw);
    }
    let view: RefundSnapshot =
        receive(client.get(url).header(header::AUTHORIZATION, auth), 200).await?;
    if view.order_id != order
        || !id(&view.user_id)
        || !id(&view.owner_id)
        || !matches!(
            view.currency.as_str(),
            "usd" | "eur" | "jpy" | "cny" | "hkd" | "sgd"
        )
        || !orange_protocol::valid_digest(&view.basis)
        || view.amount_minor != requested.unwrap_or("0")
        || !(view.maximum_minor == "0" || amount(&view.maximum_minor, 99999999))
        || (view.disputed && view.maximum_minor != "0")
        || (requested.is_none() && view.held_microcredits != "0")
        || (requested.is_some()
            && (!amount(&view.held_microcredits, i64::MAX)
                || view.amount_minor.parse::<u64>().ok() > view.maximum_minor.parse::<u64>().ok()))
        || view
            .latest
            .as_ref()
            .is_some_and(|v| !valid_entry(v, order, &view.owner_id, &view.currency))
    {
        return Err(invalid());
    }
    refund_access(handle, reference).await?;
    Ok(view)
}
pub(crate) async fn decide(
    handle: &str,
    reference: &str,
    s: RefundSnapshot,
    cancel: bool,
    confirmed: bool,
) -> Result<RefundEntry> {
    if !confirmed {
        return Err(invalid());
    }
    let (key, amount, held, action, status) = if cancel {
        let prior = s
            .latest
            .as_ref()
            .filter(|r| matches!(r.state.as_str(), "held" | "authorized" | "approval_lost"))
            .ok_or_else(invalid)?;
        (
            prior.refund_id.clone(),
            &prior.amount_minor,
            &prior.held_microcredits,
            "cancel",
            200,
        )
    } else {
        if !amount(&s.amount_minor, 99999999) {
            return Err(invalid());
        }
        (
            Uuid::new_v4().to_string(),
            &s.amount_minor,
            &s.held_microcredits,
            "request",
            201,
        )
    };
    let requested = (!cancel).then_some(s.amount_minor.as_str());
    if read(handle, reference, &s.order_id, requested).await? != s {
        return Err(failure("REFUND_CHANGED"));
    }
    let (client, auth) = refund_access(handle, reference).await?;
    let body = json!({"action":action,"refund_id":key,"order_id":s.order_id,"owner_id":s.owner_id,"user_id":s.user_id,
       "currency":s.currency,"amount_minor":amount,"held_microcredits":held,"basis":s.basis,"confirmed":true});
    let reply: RefundEntry = receive(
        client
            .post(endpoint_for(&s.order_id)?)
            .header(header::AUTHORIZATION, auth)
            .header("idempotency-key", &key)
            .header(header::CONTENT_TYPE, "application/json")
            .body(serde_json::to_vec(&body).map_err(|_| invalid())?),
        status,
    )
    .await?;
    if !valid_entry(&reply, &s.order_id, &s.owner_id, &s.currency)
        || reply.refund_id != key
        || reply.amount_minor != *amount
        || reply.held_microcredits != *held
        || reply.state != if cancel { "cancelled" } else { "held" }
    {
        return Err(failure("REFUND_UNCONFIRMED"));
    }
    refund_access(handle, reference)
        .await
        .map_err(|_| failure("REFUND_UNCONFIRMED"))?;
    Ok(reply)
}
