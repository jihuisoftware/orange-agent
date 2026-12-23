//! A lost merchant response must be recovered by reading the original refund.
//! The authenticated desktop and statement worker share the original lot.
use super::*;
#[cfg(not(feature = "transcription-input-tests"))]
#[path = "../../support/refund_admin.rs"]
mod approvals;
#[path = "../../support/payment_webhook.rs"]
mod events;

impl Settlement<'_> {
    // This offer credits exactly 18 microcredits per cent.
    fn minor(&self) -> i64 {
        (9000 - self.charge) / 18
    }
    fn returned(&self) -> i64 {
        self.minor() * 18
    }
    fn balance(&self) -> i64 {
        9000 - self.charge - self.returned()
    }
}

pub(super) async fn dispatch(c: &Case, s: &Settlement<'_>, id: &str) {
    let db = &c.f.d.store;
    let refund:Value=sqlx::query_scalar("SELECT jsonb_build_object('refund_id',refund_id,'case_id',case_id,'held_microcredits',held_units::text)
        FROM test_refund_orders WHERE order_id=$1 AND owner_id=$2 AND refund_id=$3 AND state='held'
        AND held_units=$4 AND amount_minor=$5 AND provider_refund_id IS NULL")
        .bind(s.order).bind(&c.f.owner).bind(id).bind(s.returned()).bind(s.minor())
        .fetch_one(db.pool()).await.expect("original unspent whole cents");
    assert!(
        !s.api
            .process_refund()
            .await
            .expect("await independent approval")
    );
    let finance = crate::finance_sessions::Admin::new(db, &c.f.owner).await;
    finance.approve(&c.f.owner, &refund).await;
    s.remote.refunds.lose.store(true, Ordering::SeqCst);
    let (a, b) = tokio::join!(s.api.process_refund(), s.api.process_refund());
    assert_ne!(a.expect("dispatcher"), b.expect("racing dispatcher"));
    assert_eq!(s.remote.refunds.posts.load(Ordering::SeqCst), 1);
    held(c, s, id, "unknown").await;
}

async fn held(c: &Case, s: &Settlement<'_>, id: &str, state: &str) {
    let ok: bool = sqlx::query_scalar(
        "SELECT r.state=$3 AND l.spent=$4 AND l.refunded=0
        AND w.reserved_purchased=$5 AND l.refund_held=$5 AND w.purchased=$6 AND l.available=$6
        AND NOT EXISTS(SELECT FROM test_refund_receipts WHERE refund_id=$1)
        FROM test_refund_orders r JOIN test_purchase_lots l USING(order_id,owner_id)
        JOIN wallets w USING(owner_id) WHERE r.refund_id=$1 AND r.owner_id=$2",
    )
    .bind(id)
    .bind(&c.f.owner)
    .bind(state)
    .bind(s.charge)
    .bind(s.returned())
    .bind(s.balance())
    .fetch_one(c.f.d.store.pool())
    .await
    .expect("only the remaining purchased units are held");
    assert!(ok);
}

pub(super) async fn reconcile(c: &Case, s: &Settlement<'_>, id: &str) {
    let pool = c.f.d.store.pool();
    let remote = format!("re_{}", id.replace('-', ""));
    let object = {
        let mut records = s.remote.refunds.records.lock().expect("merchant refunds");
        let entry = records
            .get_mut(&remote)
            .expect("accepted before disconnect");
        entry["status"] = json!("succeeded");
        entry.clone()
    };
    let app = s.api.router();
    let event_id = format!("evt_refund_{}", id.replace('-', ""));
    let event = json!({"id":event_id,"object":"event","livemode":false,"type":"refund.updated","data":{"object":object}});
    let now = time::OffsetDateTime::now_utc().unix_timestamp();
    let notify = |alter| events::webhook(&app, &event, merchant::SIGNING, now, alter);
    assert_eq!(notify(true).await, 403);
    let (a, b) = tokio::join!(notify(false), notify(false));
    assert_eq!((a, b), (204, 204));
    let mut collision = event.clone();
    collision["data"]["object"]["id"] = json!("re_other");
    assert_eq!(
        events::webhook(&app, &collision, merchant::SIGNING, now, false).await,
        409
    );
    held(c, s, id, "unknown").await;
    assert!(s.api.process_refund().await.expect("lookup by signed hint"));
    held(c, s, id, "pending").await;
    assert!(
        s.api
            .process_refund()
            .await
            .expect("read original merchant confirmation")
    );
    assert_eq!(notify(false).await, 204);
    // A delayed creation notice is a new event about a completed operation.
    let mut late = event.clone();
    late["id"] = json!("evt_late_creation");
    late["type"] = json!("refund.created");
    late["data"]["object"]["status"] = json!("pending");
    assert_eq!(
        events::webhook(&app, &late, merchant::SIGNING, now, false).await,
        204
    );
    assert!(!s.api.process_refund().await.expect("no repeat dispatch"));
    assert_eq!(s.remote.refunds.posts.load(Ordering::SeqCst), 1);
    let events: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM test_stripe_refund_events WHERE refund_id=$1 AND event_id=$2",
    )
    .bind(id)
    .bind(&event_id)
    .fetch_one(pool)
    .await
    .expect("deduplicated");
    assert_eq!(events, 1);
    statement(c, s).await;
    detect_drift(c, s, id).await;
    let ok: bool = sqlx::query_scalar(
        "SELECT r.state='succeeded' AND r.provider_refund_id=$3 AND rc.outcome='succeeded'
        AND l.refunded=$4 AND l.spent=$5 AND l.available=$6 AND w.purchased=$6
        AND w.reserved_purchased=0 AND l.refund_held=0 AND l.job_held=0
        AND v.earned=$8 AND v.pending_earned=0 AND v.reserved_earned=0
        AND (SELECT count(*) FROM ledger_entries WHERE transaction_id=rc.transaction_id)=2
        AND (SELECT count(*) FROM test_refund_receipts f JOIN test_refund_orders t USING(refund_id)
             WHERE t.order_id=r.order_id AND f.outcome='succeeded')=1
        FROM test_refund_orders r JOIN test_refund_receipts rc USING(refund_id)
        JOIN test_purchase_lots l USING(order_id,owner_id) JOIN wallets w USING(owner_id)
        JOIN wallets v ON v.owner_id=$7 WHERE r.refund_id=$1 AND r.owner_id=$2",
    )
    .bind(id)
    .bind(&c.f.owner)
    .bind(&remote)
    .bind(s.returned())
    .bind(s.charge)
    .bind(s.balance())
    .bind(&c.f.d.owner)
    .bind(s.units)
    .fetch_one(pool)
    .await
    .expect("refund and provider ledger");
    assert!(ok);
    println!(
        "PERSONAL_REFUND lost_response=true duplicate=true late=true posts=1 receipts=1 minor={} refunded={} remaining={} spent={} provider={}",
        s.minor(),
        s.returned(),
        s.balance(),
        s.charge,
        s.units
    );
}

async fn statement(c: &Case, s: &Settlement<'_>) {
    let pool = c.f.d.store.pool();
    let run = Uuid::new_v4().to_string();
    // Only the reporting window is injected. Do not backdate postings.
    sqlx::query("INSERT INTO test_statement_runs(run_id,merchant_id,from_unix,until_unix)
        SELECT $1,$2,t-86400,t FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint+60 AS t) x")
        .bind(&run).bind(merchant::MERCHANT).execute(pool).await.expect("fixture cutoff");
    sqlx::query(
        "INSERT INTO test_statement_sync(merchant_id,run_id,claim_until)
        VALUES($1,$2,clock_timestamp()-interval '1 second')",
    )
    .bind(merchant::MERCHANT)
    .bind(&run)
    .execute(pool)
    .await
    .expect("expired claim");
    for _ in 0..4 {
        assert!(
            s.api
                .scan_statement_page()
                .await
                .expect("resume statement page")
        );
    }
    assert!(!s.api.scan_statement_page().await.expect("already sealed"));
    let report: Value = sqlx::query_scalar(
        "SELECT report FROM test_statement_runs WHERE run_id=$1 AND completed_at IS NOT NULL",
    )
    .bind(&run)
    .fetch_one(pool)
    .await
    .expect("sealed statement");
    assert_eq!(report["observed_scan_issues"], "0", "{report}");
    let cash = &report["merchant_statement_by_settlement_currency"];
    let local = &report["local_business_by_original_currency"];
    assert_eq!(cash.as_array().expect("merchant").len(), 2);
    assert_eq!(local.as_array().expect("lots").len(), 2);
    for (i, category, flow, gross, units, fee) in [
        (0, "charge", "purchase", 500, 9000, 15),
        (1, "refund", "refund", -s.minor(), -s.returned(), 0),
    ] {
        assert_eq!(
            cash[i],
            json!({"currency":"usd","category":category,"provider_status":"available","lines":"1",
            "gross_minor":gross.to_string(),"fee_minor":fee.to_string(),"net_minor":(gross-fee).to_string()})
        );
        assert_eq!(
            local[i],
            json!({"currency":"usd","flow":flow,"entries":"1","original_minor":gross.to_string(),"purchased_bucket_change":units.to_string()})
        );
    }
    let jobs = &report["platform_wide_job_credits"];
    assert_eq!(jobs["charged_microcredits"], s.charge.to_string());
    assert_eq!(jobs["provider_pending_microcredits"], s.units.to_string());
    assert_eq!(
        jobs["platform_fee_microcredits"],
        (s.charge - s.units).to_string()
    );
    assert_eq!(jobs["promotional_microcredits_used"], "0");
    let verified: bool = sqlx::query_scalar(
        "SELECT verified FROM test_statement_job_checks WHERE run_id=$1 AND job_id=$2",
    )
    .bind(&run)
    .bind(s.job)
    .fetch_one(pool)
    .await
    .expect("job checked");
    assert!(verified);
    println!(
        "PERSONAL_RECONCILIATION cutoff=fixture resumed=true merchant_lines=2 obligations=2 issues=0 verified=true"
    );
}

// A balanced lot can still disagree with the immutable receipt. Exercise
// the refund-only page (original purchase outside the scan) without committing
// a change to any wallet, merchant record, posting or purchased balance.
async fn detect_drift(c: &Case, s: &Settlement<'_>, id: &str) {
    let mut tx =
        c.f.d
            .store
            .pool()
            .begin()
            .await
            .expect("isolated drift check");
    let changed = sqlx::query(
        "UPDATE test_purchase_lots SET refunded=refunded-1,available=available+1
        WHERE owner_id=$1 AND order_id=$2 AND refunded=$3
        AND current_database() ~ '^orange_trial_[0-9a-f]{32}$'",
    )
    .bind(&c.f.owner)
    .bind(s.order)
    .bind(s.returned())
    .execute(&mut *tx)
    .await
    .expect("uncommitted mismatch");
    assert_eq!(changed.rows_affected(), 1);
    for (merchant, expected) in [
        (merchant::MERCHANT, vec![s.order.to_owned()]),
        ("different_merchant", vec![]),
    ] {
        let found: Vec<String> =
            sqlx::query_scalar(include_str!("../../../src/payments/statement_lots.sql"))
                .bind(Vec::<String>::new())
                .bind(vec![id])
                .bind(merchant)
                .fetch_all(&mut *tx)
                .await
                .expect("refund-only check");
        assert_eq!(found, expected);
    }
    tx.rollback().await.expect("discard test drift");
    println!(
        "PERSONAL_LOT refund_only=true drift_detected=true merchant_isolated=true rolled_back=true"
    );
}
