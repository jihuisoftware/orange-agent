//! Disputes against the exact charge funding the delivered desktop order.
//! Neither the callbacks nor the merchant double write platform balances.
use super::*;
use orange_control_plane::store::StoreError;
use orange_protocol::{InvocationPurpose, SubmitJob};

#[path = "../../support/payment_webhook.rs"]
mod events;

const FIRST: &str = "dp_personal_first";
const SECOND: &str = "dp_personal_second";

async fn notify(p: &Settlement<'_>, event: &str, dispute: &str, kind: &str, alter: bool) -> u16 {
    let charge = format!("ch_{}", p.order.replace('-', ""));
    // The payload claims success even in a loss scenario. Only a separate
    // retrieval of the merchant object may restore access.
    let body = json!({"id":event,"object":"event","livemode":false,"type":format!("charge.dispute.{kind}"),
        "data":{"object":{"id":dispute,"object":"dispute","charge":charge,"status":"won"}}});
    events::webhook(
        &p.api.router(),
        &body,
        merchant::SIGNING,
        time::OffsetDateTime::now_utc().unix_timestamp(),
        alter,
    )
    .await
}
async fn observe(p: &Settlement<'_>, state: &'static str) {
    *p.remote.dispute_state.lock().expect("fixture status") = state;
    assert!(p.api.process_dispute().await.expect("merchant read"));
}
async fn check(c: &Case, p: &Settlement<'_>, blocks: i64, disposition: &str) {
    let pool = c.f.d.store.pool();
    let (count,other):(i64,i64)=sqlx::query_as("SELECT count(*) FILTER(WHERE owner_id=$1 AND order_id=$2),
      count(*) FILTER(WHERE owner_id<>$1 OR order_id<>$2) FROM test_dispute_work WHERE blocks_spend")
        .bind(&c.f.owner).bind(p.order).fetch_one(pool).await.expect("scope");
    assert_eq!((count, other), (blocks, 0));
    let released = disposition == "released";
    let ok: bool = sqlx::query_scalar(
        "SELECT e.disposition=$2 AND e.units=$3 AND s.charge=$4
        AND s.transaction_id=e.source_transaction AND s.provider_pending=$3 AND s.platform_fee=$4-$3
        AND b.purchased=$5 AND b.reserved_purchased=0 AND l.spent=$4 AND l.available=$5
        AND v.earned=$6 AND v.pending_earned=$3-$6 AND v.reserved_earned=0
        AND (SELECT count(*) FROM provider_earning_releases WHERE job_id=e.job_id)=$7
        FROM provider_earning_status e JOIN job_settlements s USING(job_id)
        JOIN wallets v ON v.owner_id=e.provider_owner JOIN wallets b ON b.owner_id=e.buyer_owner
        JOIN test_purchase_lots l ON l.order_id=$8 AND l.owner_id=b.owner_id
        WHERE e.job_id=$1 AND e.provider_owner=$9 AND e.buyer_owner=$10",
    )
    .bind(p.job)
    .bind(disposition)
    .bind(p.units)
    .bind(p.charge)
    .bind(9000 - p.charge)
    .bind(if released { p.units } else { 0 })
    .bind(i64::from(released))
    .bind(p.order)
    .bind(&c.f.d.owner)
    .bind(&c.f.owner)
    .fetch_one(pool)
    .await
    .expect("original purchase");
    assert!(ok, "expected {disposition} and unchanged balances");
}

// Isolated one-unit quote to exercise the real new-reservation fence. No
// worker or model is started for this probe.
async fn denied(c: &Case, p: &Settlement<'_>) {
    let db = &c.f.d.store;
    let root: String =
        sqlx::query_scalar("SELECT root_budget_id FROM jobs WHERE owner_id=$1 AND job_id=$2")
            .bind(&c.f.owner)
            .bind(p.job)
            .fetch_one(db.pool())
            .await
            .expect("approved budget");
    let req = SubmitJob {
        quote_id: Uuid::new_v4().to_string(),
        invocation_id: Uuid::new_v4().to_string(),
        request_projection_digest: "d".repeat(64),
        root_budget_id: root,
        purpose: InvocationPurpose::Primary,
    };
    sqlx::query("INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
        VALUES($1,$2,$3,$4,$5,'dispute-probe',1,clock_timestamp()+interval '2 minutes')")
        .bind(&req.quote_id).bind(&c.f.owner).bind(&req.root_budget_id).bind(&req.invocation_id)
        .bind(&req.request_projection_digest).execute(db.pool()).await.expect("price fixture");
    let result = db.submit(&c.f.owner, &req.invocation_id, &req).await;
    assert!(
        matches!(result, Err(StoreError::SpendingPaused)),
        "expected spending pause, got {result:?}"
    );
    let jobs: i64 = sqlx::query_scalar("SELECT count(*) FROM jobs WHERE owner_id=$1")
        .bind(&c.f.owner)
        .fetch_one(db.pool())
        .await
        .expect("no new job");
    assert_eq!(jobs, 1);
}

pub(super) async fn hold(c: &Case, p: &Settlement<'_>) {
    *p.remote.disputed_order.lock().expect("merchant charge") = Some(p.order.into());
    assert_eq!(notify(p, "evt_first", FIRST, "created", true).await, 403);
    check(c, p, 0, "ready_for_review").await;
    let (a, b) = tokio::join!(
        notify(p, "evt_first", FIRST, "created", false),
        notify(p, "evt_first", FIRST, "created", false)
    );
    assert_eq!((a, b), (204, 204));
    assert_eq!(notify(p, "evt_first", SECOND, "created", false).await, 409);
    check(c, p, 1, "disputed_purchase").await;
    // Keep the first claim inside its normal lifetime. A newer notification
    // must invalidate even a successful response still in flight.
    let (start, arrived) = tokio::sync::oneshot::channel();
    let (resume, gate) = tokio::sync::oneshot::channel();
    *p.remote.dispute_gate.lock().expect("gate") = Some((start, gate));
    let api = p.api.clone();
    let prior = tokio::spawn(async move { api.process_dispute().await });
    tokio::time::timeout(Duration::from_secs(6), arrived)
        .await
        .expect("merchant deadline")
        .expect("earlier clearance");
    assert_eq!(
        notify(p, "evt_newer", FIRST, "funds_withdrawn", false).await,
        204
    );
    resume.send(()).expect("release stale result");
    assert!(prior.await.expect("reader").expect("stale result ignored"));
    check(c, p, 1, "disputed_purchase").await;
    let versions: (i64, i64, i64) = sqlx::query_as(
        "SELECT notified,verified,
        (SELECT count(*) FROM test_dispute_observations WHERE dispute_id=$1)
        FROM test_dispute_work WHERE dispute_id=$1 AND order_id=$2",
    )
    .bind(FIRST)
    .bind(p.order)
    .fetch_one(c.f.d.store.pool())
    .await
    .expect("versions");
    assert_eq!(versions, (2, 0, 0));
    observe(p, "lost").await;
    denied(c, p).await;
    assert_eq!(notify(p, "evt_second", SECOND, "created", false).await, 204);
    observe(p, "under_review").await;
    check(c, p, 2, "disputed_purchase").await;
    assert_eq!(notify(p, "evt_closed", FIRST, "closed", false).await, 204);
    observe(p, "won").await;
    check(c, p, 1, "disputed_purchase").await;
    denied(c, p).await;
}

pub(super) async fn clear(c: &Case, p: &Settlement<'_>) {
    check(c, p, 1, "disputed_purchase").await;
    assert_eq!(notify(p, "evt_cleared", SECOND, "closed", false).await, 204);
    observe(p, "won").await;
    // Exact redelivery after clearance must not reactivate the restriction.
    assert_eq!(notify(p, "evt_second", SECOND, "created", false).await, 204);
    assert!(!p.api.process_dispute().await.expect("no duplicate work"));
    check(c, p, 0, "ready_for_review").await;
}

pub(super) async fn reopen(c: &Case, p: &Settlement<'_>) {
    check(c, p, 0, "released").await;
    assert_eq!(notify(p, "evt_appeal", FIRST, "updated", false).await, 204);
    check(c, p, 1, "released").await;
    observe(p, "appeal_under_review").await;
    check(c, p, 1, "released").await;
    denied(c, p).await;
}
pub(super) async fn recover(c: &Case, p: &Settlement<'_>) {
    assert_eq!(
        notify(p, "evt_returned", FIRST, "funds_reinstated", false).await,
        204
    );
    check(c, p, 1, "released").await;
    observe(p, "won").await;
    check(c, p, 0, "released").await;
    let cases: (i64, i64, i64) = sqlx::query_as(
        "SELECT count(distinct case_id),sum(notified)::bigint,sum(verified)::bigint
        FROM test_dispute_work WHERE order_id=$1 AND owner_id=$2 AND state='won'",
    )
    .bind(p.order)
    .bind(&c.f.owner)
    .fetch_one(c.f.d.store.pool())
    .await
    .expect("recovered cases");
    assert_eq!(cases, (2, 7, 7));
    println!(
        "PERSONAL_DISPUTE cases=2 notices=7 stale_clearance=ignored duplicate=ignored lost=blocked approval_held=true appeal=blocked released_intact={} restrictions=0",
        p.units
    );
}
