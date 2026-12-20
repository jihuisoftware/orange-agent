//! A refund intent never dispatches money. Only a separately paired personal
//! grant can freeze the unused part of one credited desktop purchase.
use super::*;
use axum::extract::{
    Query,
    rejection::{JsonRejection, QueryRejection},
};
use serde_json::json;

pub(in crate::payments) fn routes() -> Router<Arc<Payments>> {
    Router::new().route(
        "/api/v1/automation/test-refunds/{order}",
        get(quote).post(decide),
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Amount {
    amount_minor: Option<String>,
}

fn positive(v: &str) -> Result<i64, Error> {
    v.parse::<i64>()
        .ok()
        .filter(|n| (1..=99_999_999).contains(n) && n.to_string() == v)
        .ok_or(Error::Invalid)
}

async fn authorized(
    api: &Payments,
    headers: &HeaderMap,
    order: &str,
) -> Result<UserSessionGuard, Error> {
    let mut g = crate::auth::routes::refund_access(&api.identity, headers).await?;
    if !valid_order(order) {
        return Err(Error::Invalid);
    }
    let user = g.view().user_id.clone();
    let owner = g.view().personal_owner_id.clone();
    sqlx::query("SELECT 1 FROM personal_test_checkouts p JOIN test_checkout_orders o USING(order_id)
       WHERE o.order_id=$1 AND o.requester_id=$2 AND o.owner_id=$3 AND o.merchant_id=$4 AND o.state='credited'")
       .bind(order).bind(user).bind(owner).bind(&api.provider.merchant)
       .fetch_optional(&mut **g.transaction()).await?.ok_or(Error::NotFound)?;
    Ok(g)
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Consent {
    user_id: String,
    owner_id: String,
    order_id: String,
    currency: String,
    refund_id: String,
    amount_minor: String,
    held_microcredits: String,
    basis: String,
    confirmed: bool,
    action: Action,
}
#[derive(Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "snake_case")]
enum Action {
    Request,
    Cancel,
}

fn basis(r: &sqlx::postgres::PgRow, user: &str, order: &str, owner: &str) -> Result<String, Error> {
    request_digest(
        "personal.refund.lot.v1",
        &(
            user,
            order,
            owner,
            r.try_get::<&str, _>("currency")?,
            r.try_get::<i64, _>("original_units")?,
            r.try_get::<i64, _>("amount_minor")?,
            r.try_get::<i64, _>("available")?,
            r.try_get::<i64, _>("prior_minor")?,
            r.try_get::<bool, _>("disputed")?,
            r.try_get::<i64, _>("refund_count")?,
            r.try_get::<Option<&str>, _>("pending")?,
        ),
    )
    .map_err(|_| Error::Invalid)
}

impl Consent {
    pub(super) fn digest(&self) -> Result<String, Error> {
        request_digest("personal.refund.intent.v1", self).map_err(|_| Error::Invalid)
    }
    pub(super) fn verify(&self, r: &sqlx::postgres::PgRow, hold: i64) -> Result<(), Error> {
        if self.basis != basis(r, &self.user_id, &self.order_id, &self.owner_id)?
            || self.held_microcredits != hold.to_string()
        {
            return Err(Error::Conflict);
        }
        Ok(())
    }
}

async fn quote(
    State(api): State<Arc<Payments>>,
    Path(order): Path<String>,
    h: HeaderMap,
    query: Result<Query<Amount>, QueryRejection>,
) -> Result<Response, Error> {
    let mut g = authorized(&api, &h, &order).await?;
    let user = g.view().user_id.clone();
    let owner = g.view().personal_owner_id.clone();
    let Query(input) = query.map_err(|_| Error::Invalid)?;
    let r = lot_row(g.transaction(), &api.provider.merchant, &owner, &order).await?;
    let pending = r.try_get::<Option<String>, _>("pending")?;
    let disputed: bool = r.try_get("disputed")?;
    let amount = input
        .amount_minor
        .as_deref()
        .map(positive)
        .transpose()?
        .unwrap_or(0);
    if (pending.is_some() || disputed) && amount > 0 {
        return Err(Error::Conflict);
    }
    let (max, hold) = limit_and_hold(
        r.try_get("original_units")?,
        r.try_get("amount_minor")?,
        r.try_get("prior_minor")?,
        r.try_get("available")?,
        amount,
    )?;
    let latest=sqlx::query("SELECT f.* FROM personal_refund_intents i JOIN test_refund_orders f USING(refund_id,order_id)
        WHERE i.order_id=$1 AND f.owner_id=$2 AND f.requester_id=$3
        ORDER BY (f.refund_id=$4::text) DESC,i.requested_at DESC,i.refund_id DESC LIMIT 1")
        .bind(&order).bind(&owner).bind(&user).bind(&pending).fetch_optional(&mut **g.transaction()).await?;
    let status = latest.as_ref().map(projection).transpose()?;
    let response = json!({
        "user_id":user,"owner_id":owner,"order_id":order,
        "currency":r.try_get::<&str,_>("currency")?,"disputed":disputed,
        "maximum_minor":if disputed||pending.is_some(){0}else{max}.to_string(),
        "amount_minor":amount.to_string(),"held_microcredits":hold.to_string(),
        "basis":basis(&r,&user,&order,&owner)?,"latest":status,
    });
    g.finish().await?;
    Ok(private(Json(response).into_response()))
}

async fn decide(
    State(api): State<Arc<Payments>>,
    Path(order): Path<String>,
    h: HeaderMap,
    body: Result<Json<Consent>, JsonRejection>,
) -> Result<Response, Error> {
    let mut g = authorized(&api, &h, &order).await?;
    let Json(i) = body.map_err(|_| Error::Invalid)?;
    let owner = g.view().personal_owner_id.clone();
    if !i.confirmed || i.owner_id != owner || i.user_id != g.view().user_id || i.order_id != order {
        return Err(Error::Forbidden);
    }
    if h.get_all("idempotency-key").iter().count() != 1 || !orange_protocol::valid_digest(&i.basis)
    {
        return Err(Error::Invalid);
    }
    key(&h, &i.refund_id)?;
    let amount = positive(&i.amount_minor)?;
    if i.action == Action::Request {
        let req = Apply {
            refund_id: i.refund_id.clone(),
            currency: i.currency.clone(),
            amount_minor: i.amount_minor.clone(),
        };
        return reserve(&api, g, owner, order, req, Some(&i)).await;
    }
    wallet_lock(g.transaction(), &owner).await?;
    let approved: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT FROM personal_refund_intents WHERE order_id=$1 AND refund_id=$2)",
    )
    .bind(&order)
    .bind(&i.refund_id)
    .fetch_one(&mut **g.transaction())
    .await?;
    if !approved {
        return Err(Error::NotFound);
    }
    let prior = existing(
        g.transaction(),
        &owner,
        &i.refund_id,
        &api.provider.merchant,
    )
    .await?
    .ok_or(Error::NotFound)?;
    let receipt = projection(&prior)?;
    if prior.try_get::<&str, _>("requester_id")? != i.user_id
        || receipt.order_id != order
        || receipt.currency != i.currency
        || receipt.amount_minor != amount.to_string()
        || receipt.held_microcredits != i.held_microcredits
    {
        return Err(Error::Conflict);
    }
    if receipt.state != "cancelled" {
        let current = lot_row(g.transaction(), &api.provider.merchant, &owner, &order).await?;
        i.verify(&current, prior.try_get("held_units")?)?;
        if current.try_get::<Option<&str>, _>("pending")? != Some(i.refund_id.as_str()) {
            return Err(Error::Conflict);
        }
    }
    finalize(g.transaction(), &owner, &i.refund_id, "cancelled", None).await?;
    let result = projection(
        &existing(
            g.transaction(),
            &owner,
            &i.refund_id,
            &api.provider.merchant,
        )
        .await?
        .ok_or(Error::NotFound)?,
    )?;
    g.finish().await?;
    Ok(private(Json(result).into_response()))
}
