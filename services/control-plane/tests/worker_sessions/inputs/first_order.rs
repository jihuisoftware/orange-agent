//! The merchant is an ephemeral wire double. No network outside loopback.
//! The buyer has no device, grant, purchase, job or starting balance.
use super::super::personal_result::{fetch, grant};
use super::*;
use axum::{
    Router,
    body::{Body, to_bytes},
    http::Request,
};
use orange_control_plane::payments::{Payments, Sandbox};
use std::sync::atomic::Ordering;
use tower::ServiceExt;

#[path = "first_desktop.rs"]
mod driver;
#[path = "../../support/stripe_merchant.rs"]
mod merchant;
#[path = "sharing_owner.rs"]
mod sharing_owner;
use driver::Desktop;

async fn checkout(app: &Router, token: &str, path: &str, body: Value, status: u16) -> Value {
    let mut r = Request::builder()
        .uri(format!("/api/v1/automation/test-checkout/{path}"))
        .header("authorization", format!("Bearer {token}"));
    if !body.is_null() {
        r = r
            .method("POST")
            .header("content-type", "application/json")
            .header(
                "idempotency-key",
                body["order_id"].as_str().expect("checkout order id"),
            );
    }
    let response = app
        .clone()
        .oneshot(
            r.body(Body::from(body.to_string()))
                .expect("checkout request"),
        )
        .await
        .expect("checkout handler");
    let code = response.status().as_u16();
    let value: Value = serde_json::from_slice(
        &to_bytes(response.into_body(), 65536)
            .await
            .expect("checkout body"),
    )
    .expect("checkout response");
    assert_eq!(code, status, "{path}: {value}");
    value
}

async fn buy(c: &Case, app: &Router, remote: &merchant::Provider) -> String {
    let pool = c.f.d.store.pool();
    let (_, token) = grant(c, "checkout:test", "op1", &c.f.user, false).await;
    let catalog = checkout(app, &token, "catalog", Value::Null, 200).await;
    assert_eq!(catalog["test_mode"], true);
    assert_eq!(catalog["orders"], json!([]));
    let order = Uuid::new_v4().to_string();
    let intent = |action: &str| {
        json!({"user_id":c.f.user,"owner_id":c.f.owner,"merchant_id":catalog["merchant_id"],
        "order_id":order,"offer":catalog["offers"][0],"action":action})
    };
    checkout(app, &token, "orders", intent("create"), 201).await;
    let session = format!("orders/{order}/session");
    let opened = checkout(app, &token, &session, intent("open"), 200).await;
    assert_eq!(opened["state"], "open");
    let balance = || async {
        sqlx::query_scalar::<_, i64>("SELECT purchased FROM wallets WHERE owner_id=$1")
            .bind(&c.f.owner)
            .fetch_one(pool)
            .await
            .expect("purchased balance")
    };
    assert_eq!(balance().await, 0);
    let reconcile = format!("orders/{order}/reconcile");
    remote.mode.store(5, Ordering::SeqCst);
    checkout(app, &token, &reconcile, intent("reconcile"), 409).await;
    assert_eq!(balance().await, 0);
    remote.mode.store(0, Ordering::SeqCst);
    for _ in 0..2 {
        let paid = checkout(app, &token, &reconcile, intent("reconcile"), 200).await;
        assert_eq!(paid["state"], "credited");
        assert_eq!(balance().await, 9000);
    }
    order
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn zero_balance_purchase() {
    let (mut c, gateway, mut connection, mut node, journal, old_token, _) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    // Keep the existing provider and its mTLS session. Switch all buyer
    // operations to a newly provisioned personal identity and empty wallet.
    c.f.user = Uuid::new_v4().to_string();
    c.f.owner = Uuid::new_v4().to_string();
    c.budget = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
        .bind(&c.f.owner)
        .execute(pool)
        .await
        .expect("create owner");
    sqlx::query("INSERT INTO wallets(owner_id) VALUES($1)")
        .bind(&c.f.owner)
        .execute(pool)
        .await
        .expect("create wallet");
    sqlx::query("INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES($1,'purchase-fixture',$1,$2)")
        .bind(&c.f.user).bind(&c.f.owner).execute(pool).await.expect("create user");
    sqlx::query("INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES($1,$2,$1,9000)")
        .bind(&c.budget).bind(&c.f.owner).execute(pool).await.expect("create budget");
    let empty: bool = sqlx::query_scalar(
        "SELECT gift+earned+purchased=0 AND NOT EXISTS(SELECT FROM nodes WHERE owner_id=$1)
        AND NOT EXISTS(SELECT FROM jobs WHERE owner_id=$1) FROM wallets WHERE owner_id=$1",
    )
    .bind(&c.f.owner)
    .fetch_one(pool)
    .await
    .expect("empty account");
    assert!(empty);
    operator(&["start", "--sandbox-funds"]);
    let (remote, addr, stop, server) = merchant::start().await;
    let app = Payments::new(
        c.f.identity.clone(),
        Sandbox::loopback_fixture(merchant::config(), addr).expect("sandbox provider"),
    )
    .router();
    sqlx::query(
        "INSERT INTO test_credit_offers VALUES($1,'dev-pack','price_devUnits','usd',500,9000,true)",
    )
    .bind(merchant::MERCHANT)
    .execute(pool)
    .await
    .expect("test offer");
    sqlx::query("INSERT INTO personal_test_merchants VALUES($1,'fixture_us','stripe_test','hosted_inference',true)")
        .bind(merchant::MERCHANT).execute(pool).await.expect("isolated merchant profile");
    sqlx::query("INSERT INTO personal_test_billing_regions VALUES($1,$2,'us')")
        .bind(&c.f.owner)
        .bind(merchant::MERCHANT)
        .execute(pool)
        .await
        .expect("test billing region");
    sqlx::query("INSERT INTO personal_test_tariffs SELECT $1,'dev-pack','starter','us','usd',500,
        'loopback_v1',1,1,0,0,t-60,t+1800 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
        .bind(merchant::MERCHANT).execute(pool).await.expect("regional test offer");

    let (_, token) = grant(&c, "text:order", "ot1", &c.f.user, false).await;
    let owner = sharing_owner::Owner::authorize(&c, &token, &old_token).await;
    let (key, request) = selected(&c, &token, false).await;
    assert_eq!(
        call(&c, &old_token, "offers/review", Some(&key), &request)
            .await
            .0,
        403
    );
    let mut desktop = if let Some(path) = std::env::var_os("ORANGE_FIRST_DESKTOP") {
        Some(Desktop::start(&c, path, app.clone()).await)
    } else {
        None
    };
    let (order, key, job) = if let Some(driver) = desktop.as_mut() {
        // Flutter may build its native assets on a cold machine. Keep this
        // real mTLS session live, never synthesize presence or change DB time.
        let submission = driver.submit(&c, &remote);
        tokio::pin!(submission);
        loop {
            tokio::select! {
                result=&mut submission=>break result,
                _=tokio::time::sleep(Duration::from_secs(10))=>{
                    assert!(connection.heartbeat_node_control("priced-test",&mut node).await.expect("real idle heartbeat").is_empty());
                }
            }
        }
    } else {
        let order = buy(&c, &app, &remote).await;
        let approved = approve_selection(&c, &token, &key, &request).await;
        let max = approved["terms"]["quote"]["max_amount"].clone();
        assert_eq!(
            approved["hold"],
            json!({"gift":"0","earned":"0","purchased":max})
        );
        let (code, job) = call(&c, &token, "submit", Some(&key), &approved).await;
        assert_eq!(code, 200, "{job}");
        (order, key, job)
    };
    assert_eq!(remote.posts.load(Ordering::SeqCst), 1);
    stop.send(()).expect("stop merchant");
    server.await.expect("merchant exit");

    let id = job["job_id"].as_str().expect("first job id");
    // An isolated restore drill snapshots a real queued, funded order before
    // its first dispatch. Never persist the session token in this barrier.
    if let Some(dir) = std::env::var_os("ORANGE_TEST_PERSONAL_SNAPSHOT") {
        let root = std::path::Path::new(&dir);
        assert!(
            root.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("oa-transfer-test-")
        );
        std::fs::File::create_new(root.join("held")).expect("hold barrier");
        tokio::time::timeout(Duration::from_secs(20), async {
            while !root.join("copied").exists() {
                tokio::time::sleep(Duration::from_millis(40)).await;
            }
        })
        .await
        .expect("snapshot deadline");
    }
    let current = execute_trial(&c, connection, node, journal).await;
    let (charge,pending,fee,available,spent,verified):(i64,i64,i64,i64,i64,bool)=sqlx::query_as(
        "SELECT r.charge,r.provider_pending,r.platform_fee,l.available,l.spent,r.verified AND l.job_held=0
          AND w.purchased=l.available AND w.reserved_purchased=0 AND v.pending_earned=r.provider_pending
          AND r.buyer=$2 AND r.provider=$3 AND a.charged=r.charge
          FROM personal_trial_receipts r JOIN test_job_lot_allocations a USING(job_id)
          JOIN test_purchase_lots l ON l.order_id=a.order_id AND l.owner_id=r.buyer
          JOIN wallets w ON w.owner_id=r.buyer JOIN wallets v ON v.owner_id=r.provider
          WHERE r.job_id=$1 AND a.order_id=$4").bind(id).bind(&c.f.owner).bind(&c.f.d.owner).bind(&order).fetch_one(pool).await.expect("purchase receipt");
    assert!(verified && charge > 0 && pending > 0);
    assert_eq!(
        (spent, available, pending + fee),
        (charge, 9000 - charge, charge)
    );
    if let Some(driver) = desktop {
        driver.read_back(&c).await;
    }
    let (_, read) = grant(&c, "text:result", "oy1", &c.f.user, false).await;
    let path = format!("/api/v1/automation/text-result/orders/{key}/jobs/{id}");
    let (status, result) = fetch(&c, &read, &path, false).await;
    assert_eq!(status, 200, "{result}");
    assert!(
        result["text"]
            .as_str()
            .expect("committed text")
            .to_lowercase()
            .contains("orange")
    );
    owner.withdraw().await;
    invite(&c, 1000);
    assert_eq!(fetch(&c, &read, &path, false).await.0, 404);
    let bill = call(&c, &token, &format!("assessment/{key}"), None, &Value::Null).await;
    assert_eq!(bill.1["verified"], true);
    current.close();
    gateway.stop().await;
    println!(
        "PERSONAL_FIRST merchant=loopback initial=0 nodes=0 credited=9000 charge={charge} pending={pending} fee={fee} balance={available} withdrawn_read=denied"
    );
}
