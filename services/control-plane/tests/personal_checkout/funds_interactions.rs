//! Private test process only. Used with the signed desktop bridge. The merchant
//! accepts one checkout and deliberately loses its response. No refund is sent.
use super::*;
use crate::payment_webhook::webhook;
use std::{path::Path, time::Duration};

async fn wait(root: &Path, name: &str) {
    tokio::time::timeout(Duration::from_secs(150), async {
        while !root.join(name).is_file() {
            tokio::time::sleep(Duration::from_millis(60)).await;
        }
    })
    .await
    .expect("desktop gate timed out");
}
fn signal(root: &Path, name: &str) {
    std::fs::File::create_new(root.join(name)).expect("one signal per gate");
}

async fn totals(db: &Store, order: &str) -> (i64, i64, i64, i64, i64) {
    sqlx::query_as(
        "SELECT purchased,reserved_purchased,available,refund_held,refunded
        FROM wallets JOIN test_purchase_lots USING(owner_id) WHERE order_id=$1",
    )
    .bind(order)
    .fetch_one(db.pool())
    .await
    .expect("purchase and its wallet")
}

// Import an in-flight historical refund and its matching immutable hold. No
// approval is issued and no creation/dispatch path is called by this test.
async fn pending_history(db: &Store, order: &str, owner: &str, user: &str) -> (String, Value) {
    let refund = uid();
    let case_id = uid();
    let key = uid();
    let binding = Uuid::new_v4().simple().to_string();
    let remote_id = format!("re_{}", refund.replace('-', ""));
    let mut tx = db.pool().begin().await.expect("fixture transaction");
    let (payment,charge):(String,String)=sqlx::query_as("SELECT payment_intent,charge_id FROM test_credit_fulfillments
        WHERE order_id=$1 AND owner_id=$2 AND currency='usd' AND amount_minor=500 AND microcredits=9000")
        .bind(order).bind(owner).fetch_one(&mut *tx).await.expect("original purchase");
    sqlx::query("INSERT INTO reconciliation_cases(case_id,owner_id,environment,business_ref,state,next_check_at)
        VALUES($1,$2,'dev',$3,'waiting_external',1)").bind(&case_id).bind(owner).bind(format!("test-refund:{refund}"))
        .execute(&mut *tx).await.expect("historical case");
    sqlx::query("INSERT INTO test_refund_orders(refund_id,order_id,owner_id,requester_id,case_id,currency,amount_minor,
        held_units,prior_minor,target_version,state,dispatch_binding,provider_refund_id,next_check)
        VALUES($1,$2,$3,$4,$5,'usd',100,1800,0,$6,'pending',$7,$8,clock_timestamp()+interval '1 day')")
        .bind(&refund).bind(order).bind(owner).bind(user).bind(case_id).bind(hash_secret(&refund)).bind(&binding)
        .bind(&remote_id).execute(&mut *tx).await.expect("pending refund fixture");
    for (statement, id) in [
        (
            "UPDATE wallets SET purchased=purchased-1800,reserved_purchased=reserved_purchased+1800 WHERE owner_id=$1 AND purchased=9000",
            owner,
        ),
        (
            "UPDATE test_purchase_lots SET available=available-1800,refund_held=refund_held+1800 WHERE order_id=$1 AND available=9000",
            order,
        ),
    ] {
        assert_eq!(
            sqlx::query(statement)
                .bind(id)
                .execute(&mut *tx)
                .await
                .expect("original hold")
                .rows_affected(),
            1
        );
    }
    sqlx::query(
        "INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES($1,$2,$3)",
    )
    .bind(&key)
    .bind(format!("test-refund-hold:{refund}"))
    .bind(owner)
    .execute(&mut *tx)
    .await
    .expect("hold posting");
    sqlx::query("INSERT INTO ledger_entries(transaction_id,account,amount) VALUES ($1,$2,-1800),($1,$3,1800)")
        .bind(key).bind(format!("{owner}:purchased:available")).bind(format!("{owner}:purchased:refund-held"))
        .execute(&mut *tx).await.expect("balanced hold");
    tx.commit().await.expect("import pending history");
    let remote = json!({"id":remote_id,"object":"refund","amount":100,"currency":"usd","charge":charge,"payment_intent":payment,
        "livemode":false,"status":"pending","metadata":{"orange_refund_id":refund,"orange_order_id":order,"orange_binding":binding}});
    (refund, remote)
}

#[tokio::test]
async fn delayed_credit_then_failed_refund() {
    let root =
        std::path::PathBuf::from(std::env::var_os("ORANGE_FUNDS_WORK").expect("private workspace"));
    assert!(root.is_absolute() && root.is_dir() && !root.is_symlink());
    let db = db().await;
    let (p, addr, stop, server) = merchant::start().await;
    p.mode.store(1, Ordering::SeqCst);
    let cfg: UserOidcConfig = serde_json::from_slice(
        &std::fs::read(std::env::var("ORANGE_TEST_USER_CONFIG_FILE").expect("fixture path"))
            .expect("read"),
    )
    .expect("config");
    assert_eq!(cfg.issuer, "http://127.0.0.1:44180/realms/orange-dev");
    assert_eq!(cfg.environment, "dev");
    let identity = UserIdentity::discover(db.pool().clone(), cfg)
        .await
        .expect("OIDC");
    let payments = Payments::new(
        identity.clone(),
        Sandbox::loopback_fixture(merchant::config(), addr).expect("loopback only"),
    );
    let router = payments
        .router()
        .merge(orange_control_plane::auth::routes::router(identity));
    let app = router.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("private listener");
    let port = listener.local_addr().expect("port").port();
    let serving =
        tokio::spawn(async move { axum::serve(listener, router).await.expect("local API") });
    std::fs::write(root.join("port.tmp"), port.to_string()).expect("port");
    std::fs::rename(root.join("port.tmp"), root.join("port")).expect("ready");
    wait(&root, "unknown-checked").await;
    let (order, owner, user): (String, String, String) = sqlx::query_as(
        "SELECT order_id,owner_id,requester_id FROM test_checkout_orders
        WHERE state='unknown' AND session_id IS NULL AND checkout_url IS NULL",
    )
    .fetch_one(db.pool())
    .await
    .expect("lost merchant reply");
    assert_eq!(p.posts.load(Ordering::SeqCst), 1);
    let sid = format!("cs_test_{}", order.replace('-', ""));
    let ts = time::OffsetDateTime::now_utc().unix_timestamp();
    let event = json!({"id":"evt_delayed","object":"event","type":"checkout.session.completed","livemode":false,
        "data":{"object":{"id":sid,"object":"checkout.session","metadata":{"orange_order_id":order},"amount_total":999999,"payment_status":"paid"}}});
    assert_eq!(
        webhook(&app, &event, merchant::SIGNING, ts - 601, false).await,
        403
    );
    assert_eq!(
        webhook(&app, &event, merchant::SIGNING, ts, true).await,
        403
    );
    let replies = tokio::join!(
        webhook(&app, &event, merchant::SIGNING, ts, false),
        webhook(&app, &event, merchant::SIGNING, ts, false)
    );
    assert_eq!(replies, (204, 204));
    let early:(i64,i64,i64)=sqlx::query_as("SELECT purchased,(SELECT count(*) FROM test_stripe_work),(SELECT count(*) FROM test_credit_fulfillments) FROM wallets WHERE owner_id=$1")
        .bind(&owner).fetch_one(db.pool()).await.expect("notification is not a payment");
    assert_eq!(early, (0, 1, 0));
    signal(&root, "notice-only");
    wait(&root, "still-unknown").await;
    p.mode.store(0, Ordering::SeqCst);
    let (a, b) = tokio::join!(payments.process_one(), payments.process_one());
    assert_eq!(
        u8::from(a.expect("first consumer")) + u8::from(b.expect("second consumer")),
        1
    );
    assert_eq!(totals(&db, &order).await, (9000, 0, 9000, 0, 0));
    let mut late = event.clone();
    late["id"] = json!("evt_late_expiry");
    late["type"] = json!("checkout.session.expired");
    assert_eq!(
        webhook(&app, &late, merchant::SIGNING, ts, false).await,
        204
    );
    assert_eq!(
        webhook(&app, &event, merchant::SIGNING, ts, false).await,
        204
    );
    assert!(payments.process_one().await.expect("late notification"));
    assert!(!payments.process_one().await.expect("no redelivery work"));
    let facts:(String,i64,i64,i64)=sqlx::query_as("SELECT state,(SELECT count(*) FROM test_checkout_orders),
        (SELECT count(*) FROM test_credit_fulfillments),(SELECT count(*) FROM personal_wallet_activity) FROM test_checkout_orders WHERE order_id=$1")
        .bind(&order).fetch_one(db.pool()).await.expect("single order");
    assert_eq!(facts, ("credited".into(), 1, 1, 1));
    signal(&root, "credited");
    wait(&root, "credit-observed").await;
    let (refund, mut remote) = pending_history(&db, &order, &owner, &user).await;
    assert_eq!(totals(&db, &order).await, (7200, 1800, 7200, 1800, 0));
    let rid = remote["id"].as_str().expect("refund id").to_owned();
    p.refunds
        .records
        .lock()
        .expect("fixture")
        .insert(rid.clone(), remote.clone());
    signal(&root, "hold");
    wait(&root, "hold-observed").await;
    remote["status"] = json!("failed");
    let event = json!({"id":"evt_refund_delayed_failure","object":"event","type":"refund.failed","livemode":false,"data":{"object":remote}});
    let now = time::OffsetDateTime::now_utc().unix_timestamp();
    for _ in 0..2 {
        assert_eq!(
            webhook(&app, &event, merchant::SIGNING, now, false).await,
            204
        );
    }
    assert!(payments.process_refund().await.expect("recheck pending"));
    assert_eq!(totals(&db, &order).await, (7200, 1800, 7200, 1800, 0));
    // Only the original merchant object's independently verified failure
    // restores credits. A conflicting, stale event is merely a scheduling hint.
    p.refunds
        .records
        .lock()
        .expect("fixture")
        .insert(rid, remote);
    let mut hint = event.clone();
    hint["id"] = json!("evt_refund_late");
    hint["type"] = json!("refund.updated");
    hint["data"]["object"]["status"] = json!("succeeded");
    assert_eq!(
        webhook(&app, &hint, merchant::SIGNING, now, false).await,
        204
    );
    let (a, b) = tokio::join!(payments.process_refund(), payments.process_refund());
    assert_eq!(
        u8::from(a.expect("first refund consumer")) + u8::from(b.expect("second refund consumer")),
        1
    );
    assert_eq!(
        webhook(&app, &event, merchant::SIGNING, now, false).await,
        204
    );
    assert!(
        !payments
            .process_refund()
            .await
            .expect("no outstanding refunds")
    );
    assert_eq!(totals(&db, &order).await, (9000, 0, 9000, 0, 0));
    let receipt:(String,String,i64,i64,i64)=sqlx::query_as("SELECT r.state,c.outcome,(SELECT count(*) FROM test_refund_receipts),
       (SELECT count(*) FROM personal_wallet_activity),(SELECT count(*) FROM ledger_transactions) FROM test_refund_orders r
       JOIN test_refund_receipts c USING(refund_id) WHERE r.refund_id=$1 AND r.order_id=$2 AND r.owner_id=$3")
       .bind(&refund).bind(&order).bind(&owner).fetch_one(db.pool()).await.expect("restoration");
    assert_eq!(receipt, ("failed".into(), "failed".into(), 1, 3, 3));
    let bad:i64=sqlx::query_scalar("SELECT count(*) FROM (SELECT transaction_id FROM ledger_entries GROUP BY transaction_id HAVING SUM(amount)<>0) bad")
        .fetch_one(db.pool()).await.expect("balanced transactions");
    assert_eq!(bad, 0);
    signal(&root, "restored");
    wait(&root, "verified").await;
    assert_eq!(p.posts.load(Ordering::SeqCst), 1);
    assert_eq!(p.refunds.posts.load(Ordering::SeqCst), 0);
    let active: i64 =
        sqlx::query_scalar("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")
            .fetch_one(db.pool())
            .await
            .expect("revoked");
    assert_eq!(active, 0);
    serving.abort();
    assert!(serving.await.expect_err("server stopped").is_cancelled());
    stop.send(()).expect("stop");
    server.await.expect("merchant stopped");
    println!(
        "FUNDS_RESULT posts=1 credits=9000 pre_reconciliation=0 refund_posts=0 held=1800 restored=1800 pending=0 receipts=1 balanced=3 revoked=all"
    );
}
