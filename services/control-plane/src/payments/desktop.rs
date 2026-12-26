//! Personal sandbox Checkout. No amount, status or order identity is taken from
//! a browser return. Only verified merchant evidence can post wallet entries.
use super::*;
use crate::auth::routes::checkout_access;
use axum::extract::{
    Query,
    rejection::{JsonRejection, QueryRejection},
};
use serde_json::json;

// The only browser navigation in the personal Checkout API. Keep this
// endpoint static and independent of the order, session and query string.
pub(super) const RETURN_PATH: &str = "/api/v1/automation/test-checkout/return";

pub(super) fn routes() -> Router<Arc<Payments>> {
    Router::new()
        .route("/api/v1/automation/test-checkout/catalog", get(catalog))
        .route("/api/v1/automation/test-checkout/orders", post(prepare))
        .route("/api/v1/automation/test-checkout/orders/{order}", get(read))
        .route(
            "/api/v1/automation/test-checkout/orders/{order}/session",
            post(open),
        )
        .route(
            "/api/v1/automation/test-checkout/orders/{order}/cancel",
            post(cancel_order),
        )
        .route(
            "/api/v1/automation/test-checkout/orders/{order}/reconcile",
            post(refresh),
        )
        .route(RETURN_PATH, get(returned))
}

async fn returned() -> Response {
    let mut r =
        private("请返回 Orange Agent 桌面端查询原测试订单。此页面不代表支付成功。".into_response());
    r.headers_mut().insert(
        "content-security-policy",
        "default-src 'none'; frame-ancestors 'none'"
            .parse()
            .expect("static"),
    );
    r.headers_mut()
        .insert("referrer-policy", "no-referrer".parse().expect("static"));
    r
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    after: Option<String>,
}

async fn catalog(
    State(api): State<Arc<Payments>>,
    h: HeaderMap,
    query: Result<Query<Page>, QueryRejection>,
) -> Result<Response, Error> {
    let mut g = checkout_access(&api.identity, &h).await?;
    let Query(page) = query.map_err(|_| Error::Invalid)?;
    let owner = g.view().personal_owner_id.clone();
    let user = g.view().user_id.clone();
    let merchant = &api.provider.merchant;
    let offers=sqlx::query("SELECT f.offer_id,f.currency,f.amount_minor,f.microcredits,t.terms AS personal_terms
        FROM test_credit_offers f LEFT JOIN personal_test_merchants m USING(merchant_id)
        LEFT JOIN personal_test_price_terms t USING(merchant_id,offer_id)
        LEFT JOIN personal_test_billing_regions b ON b.merchant_id=t.merchant_id AND b.region=t.region AND b.owner_id=$2
        WHERE f.merchant_id=$1 AND f.enabled AND (m.merchant_id IS NULL OR
            (m.active AND b.owner_id IS NOT NULL AND t.starts_unix<=extract(epoch FROM clock_timestamp())
                      AND extract(epoch FROM clock_timestamp())<t.expires_unix))
        ORDER BY f.offer_id LIMIT 101")
        .bind(merchant).bind(&owner).fetch_all(&mut **g.transaction()).await?;
    if offers.len() > 100 {
        return Err(Error::Unavailable);
    }
    let offers = offers.iter().map(offer).collect::<Result<Vec<_>, _>>()?;
    let cursor = if let Some(id) = page.after {
        if !valid_order(&id) {
            return Err(Error::Invalid);
        }
        Some(sqlx::query_scalar::<_,i64>("SELECT order_sequence FROM test_checkout_orders JOIN personal_test_checkouts USING(order_id)
            WHERE order_id=$1 AND owner_id=$2 AND requester_id=$3 AND merchant_id=$4")
            .bind(id).bind(&owner).bind(&user).bind(merchant).fetch_optional(&mut **g.transaction()).await?.ok_or(Error::NotFound)?)
    } else {
        None
    };
    let rows=sqlx::query("SELECT o.personal_terms,o.order_id,o.owner_id,o.state,o.offer_id,f.currency,f.amount_minor,f.microcredits,
        coalesce(o.dispatched_at<clock_timestamp()-interval '30 seconds',false) AS abandoned,NULL::text AS checkout_url
        FROM test_checkout_orders o JOIN personal_test_checkouts USING(order_id) JOIN test_credit_offers f USING(merchant_id,offer_id)
        WHERE o.owner_id=$1 AND o.requester_id=$2 AND o.merchant_id=$3 AND ($4::bigint IS NULL OR o.order_sequence<$4)
        ORDER BY o.order_sequence DESC LIMIT 21").bind(&owner).bind(&user).bind(merchant).bind(cursor).fetch_all(&mut **g.transaction()).await?;
    let orders = rows
        .iter()
        .take(20)
        .map(view)
        .collect::<Result<Vec<_>, _>>()?;
    let next = if rows.len() > 20 {
        orders.last().map(|o| o.order_id.as_str())
    } else {
        None
    };
    // The spending restriction is account-wide. Never disclose a merchant
    // dispute key, another requester or an order outside this authorized page.
    let visible: Vec<_> = orders.iter().map(|o| o.order_id.clone()).collect();
    let (paused, restricted): (bool, Vec<String>) = sqlx::query_as(
        "SELECT count(*)>0, COALESCE(array_agg(DISTINCT order_id ORDER BY order_id)
          FILTER (WHERE order_id=ANY($2::text[]) AND merchant_id=$3),ARRAY[]::text[])
          FROM test_dispute_work WHERE owner_id=$1 AND blocks_spend",
    )
    .bind(&owner)
    .bind(visible)
    .bind(merchant)
    .fetch_one(&mut **g.transaction())
    .await?;
    g.finish().await?;
    Ok(private(Json(json!({"test_mode":true,"spending_paused":paused,"restricted_orders":restricted,"merchant_id":merchant,"user_id":user,"owner_id":owner,"offers":offers,"orders":orders,"next_cursor":next})).into_response()))
}

#[derive(Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
enum Action {
    Create,
    Open,
    Cancel,
    Reconcile,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Intent {
    user_id: String,
    owner_id: String,
    merchant_id: String,
    order_id: String,
    offer: Offer,
    action: Action,
}
impl Intent {
    fn validate(&self, h: &HeaderMap, order: &str, action: Action) -> Result<(), Error> {
        if self.order_id != order
            || self.action != action
            || h.get_all("idempotency-key").iter().count() != 1
        {
            return Err(Error::Invalid);
        }
        key(h, order)
    }
    async fn access(&self, api: &Payments, h: &HeaderMap) -> Result<UserSessionGuard, Error> {
        let g = checkout_access(&api.identity, h).await?;
        if self.user_id != g.view().user_id
            || self.owner_id != g.view().personal_owner_id
            || self.merchant_id != api.provider.merchant
        {
            return Err(Error::Forbidden);
        }
        Ok(g)
    }
}
pub(super) async fn require_desktop(g: &mut UserSessionGuard, id: &str) -> Result<(), Error> {
    let visible: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT 1 FROM personal_test_checkouts WHERE order_id=$1)",
    )
    .bind(id)
    .fetch_one(&mut **g.transaction())
    .await?;
    if !visible {
        return Err(Error::NotFound);
    }
    Ok(())
}

pub(super) async fn checked(
    api: &Payments,
    h: &HeaderMap,
    order: &str,
    i: &Intent,
) -> Result<UserSessionGuard, Error> {
    let mut g = i.access(api, h).await?;
    require_desktop(&mut g, order).await?;
    let r = order_row(&mut g, &i.owner_id, order, &i.merchant_id).await?;
    if offer(&r)? != i.offer {
        return Err(Error::Conflict);
    }
    Ok(g)
}

pub(super) async fn current(
    api: &Payments,
    h: &HeaderMap,
    order: &str,
    i: &Intent,
) -> Result<Response, Error> {
    let mut g = checked(api, h, order, i).await?;
    let result = view(&order_row(&mut g, &i.owner_id, order, &i.merchant_id).await?)?;
    g.finish().await?;
    Ok(private(Json(result).into_response()))
}

async fn read(
    State(api): State<Arc<Payments>>,
    Path(order): Path<String>,
    h: HeaderMap,
) -> Result<Response, Error> {
    let mut g = checkout_access(&api.identity, &h).await?;
    let owner = g.view().personal_owner_id.clone();
    require_desktop(&mut g, &order).await?;
    let result = view(&order_row(&mut g, &owner, &order, &api.provider.merchant).await?)?;
    g.finish().await?;
    Ok(private(Json(result).into_response()))
}
async fn prepare(
    State(api): State<Arc<Payments>>,
    h: HeaderMap,
    body: Result<Json<Intent>, JsonRejection>,
) -> Result<Response, Error> {
    let Json(i) = body.map_err(|_| Error::Invalid)?;
    i.validate(&h, &i.order_id, Action::Create)?;
    let g = i.access(&api, &h).await?;
    let req = OrderRequest {
        order_id: i.order_id,
        offer_id: i.offer.offer_id.clone(),
    };
    create_order(&api, g, i.owner_id, req, Some(&i.offer)).await
}
async fn open(
    State(api): State<Arc<Payments>>,
    Path(order): Path<String>,
    h: HeaderMap,
    body: Result<Json<Intent>, JsonRejection>,
) -> Result<Response, Error> {
    let Json(i) = body.map_err(|_| Error::Invalid)?;
    i.validate(&h, &order, Action::Open)?;
    let g = checked(&api, &h, &order, &i).await?;
    launch(&api, g, h, i.owner_id.clone(), order, Some(&i)).await
}
async fn cancel_order(
    State(api): State<Arc<Payments>>,
    Path(order): Path<String>,
    h: HeaderMap,
    body: Result<Json<Intent>, JsonRejection>,
) -> Result<Response, Error> {
    let Json(i) = body.map_err(|_| Error::Invalid)?;
    i.validate(&h, &order, Action::Cancel)?;
    let g = checked(&api, &h, &order, &i).await?;
    cancel_before_dispatch(&api, g, i.owner_id, order).await
}
async fn refresh(
    State(api): State<Arc<Payments>>,
    Path(order): Path<String>,
    h: HeaderMap,
    body: Result<Json<Intent>, JsonRejection>,
) -> Result<Response, Error> {
    let Json(i) = body.map_err(|_| Error::Invalid)?;
    i.validate(&h, &order, Action::Reconcile)?;
    let g = checked(&api, &h, &order, &i).await?;
    reconcile_session(&api, g, h, i.owner_id.clone(), order, Some(&i)).await
}
