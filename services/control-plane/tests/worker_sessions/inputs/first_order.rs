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
pub(super) mod sharing_owner;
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

#[path = "purchase_dispute.rs"]
mod dispute;
#[path = "purchase_income.rs"]
mod income;
#[path = "order_recovery.rs"]
mod recovery;
#[path = "purchase_refund.rs"]
mod refund;

pub(super) fn settling() -> bool {
    std::env::var("ORANGE_TEST_SETTLE_PURCHASE").as_deref() == Ok("1")
}

pub(super) async fn fresh_buyer(c: &mut Case) {
    provision_buyer(c, !settling()).await;
}

pub(super) async fn provision_buyer(c: &mut Case, with_budget: bool) {
    let pool = c.f.d.store.pool();
    // Keep the existing provider and its mTLS session. Switch all buyer
    // operations to a newly provisioned personal identity and empty wallet.
    c.f.user = Uuid::new_v4().to_string();
    c.f.owner = Uuid::new_v4().to_string();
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
    c.budget.clear();
    if with_budget {
        c.budget =
            c.f.d
                .store
                .create_budget(
                    &c.f.owner,
                    "new-personal-budget",
                    &orange_protocol::CreateBudget {
                        scope_id: Uuid::new_v4().to_string(),
                        limit: "9000".to_owned().try_into().expect("limit"),
                    },
                )
                .await
                .expect("buyer budget")
                .root_budget_id;
    }
    let empty: bool = sqlx::query_scalar(
        "SELECT gift+earned+purchased=0 AND NOT EXISTS(SELECT FROM nodes WHERE owner_id=$1)
        AND NOT EXISTS(SELECT FROM jobs WHERE owner_id=$1) FROM wallets WHERE owner_id=$1",
    )
    .bind(&c.f.owner)
    .fetch_one(pool)
    .await
    .expect("empty account");
    assert!(empty);
    if settling() {
        let count: i64 = sqlx::query_scalar("SELECT count(*) FROM budget_roots WHERE owner_id=$1")
            .bind(&c.f.owner)
            .fetch_one(pool)
            .await
            .expect("no budgets");
        assert_eq!(count, 0);
    }
}

async fn checkout_fixture(
    c: &Case,
) -> (
    std::sync::Arc<merchant::Provider>,
    Payments,
    tokio::sync::oneshot::Sender<()>,
    tokio::task::JoinHandle<()>,
) {
    let pool = c.f.d.store.pool();
    let (remote, addr, stop, server) = merchant::start().await;
    let app = Payments::new(
        c.f.identity.clone(),
        Sandbox::loopback_fixture(merchant::config(), addr).expect("sandbox provider"),
    );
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

    (remote, app, stop, server)
}

async fn receipt(c: &Case, id: &str, order: &str) -> (i64, i64, i64, i64) {
    check_lot(c, id, order, 9000).await
}
async fn check_lot(c: &Case, id: &str, order: &str, initial: i64) -> (i64, i64, i64, i64) {
    let pool = c.f.d.store.pool();
    let (charge,pending,fee,available,spent,verified):(i64,i64,i64,i64,i64,bool)=sqlx::query_as(
        "SELECT r.charge,r.provider_pending,r.platform_fee,l.available,l.spent,r.verified AND l.job_held=0
          AND w.purchased=l.available AND w.reserved_purchased=0 AND v.pending_earned=r.provider_pending
          AND r.buyer=$2 AND r.provider=$3 AND a.charged=r.charge
          FROM personal_trial_receipts r JOIN test_job_lot_allocations a USING(job_id)
          JOIN test_purchase_lots l ON l.order_id=a.order_id AND l.owner_id=r.buyer
          JOIN wallets w ON w.owner_id=r.buyer JOIN wallets v ON v.owner_id=r.provider
          WHERE r.job_id=$1 AND a.order_id=$4").bind(id).bind(&c.f.owner).bind(&c.f.d.owner).bind(order).fetch_one(pool).await.expect("purchase receipt");
    assert!(verified && charge > 0 && pending > 0);
    assert_eq!(
        (spent, available, pending + fee),
        (charge, initial - charge, charge)
    );
    if settling() {
        let budget: (i64, i64, i64) = sqlx::query_as(
            "SELECT limit_amount,spent,reserved FROM budget_roots WHERE owner_id=$1",
        )
        .bind(&c.f.owner)
        .fetch_one(pool)
        .await
        .expect("approved budget");
        assert_eq!(budget, (9000, charge, 0));
        println!(
            "PERSONAL_PURCHASE initial=0 nodes=0 sandbox=9000 spent={spent} available={available} pending={pending} fee={fee}"
        );
    }
    (charge, pending, fee, available)
}

struct Settlement<'a> {
    job: &'a str,
    order: &'a str,
    charge: i64,
    units: i64,
    api: &'a Payments,
    remote: &'a merchant::Provider,
}

pub(super) struct Purchase {
    remote: std::sync::Arc<merchant::Provider>,
    api: Payments,
    stop: tokio::sync::oneshot::Sender<()>,
    server: tokio::task::JoinHandle<()>,
    driver: Desktop,
    order: String,
    pub(super) job: String,
}

impl Purchase {
    pub(super) async fn submit(c: &Case, gateway: &Running) -> Self {
        let (remote, api, stop, server) = checkout_fixture(c).await;
        let mut driver = Desktop::start(
            c,
            std::env::var_os("ORANGE_FIRST_DESKTOP").expect("desktop"),
            api.router(),
        )
        .await;
        let (order, _, job) = driver.submit(c, &remote, Some(gateway)).await;
        assert_eq!(remote.posts.load(Ordering::SeqCst), 1);
        Self {
            remote,
            api,
            stop,
            server,
            driver,
            order,
            job: job["job_id"].as_str().expect("job").to_owned(),
        }
    }
    pub(super) async fn finish(self, c: &Case) {
        let (charge, units, _, _) = receipt(c, &self.job, &self.order).await;
        let settlement = Settlement {
            job: &self.job,
            order: &self.order,
            charge,
            units,
            api: &self.api,
            remote: &self.remote,
        };
        self.driver.read_back(c, Some(settlement)).await;
        self.stop.send(()).expect("stop merchant");
        self.server.await.expect("merchant exit");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn zero_balance_purchase() {
    let (mut c, gateway, mut connection, mut node, journal, old_token, _) = trial_fixture().await;
    fresh_buyer(&mut c).await;
    let pool = c.f.d.store.pool();
    operator(&["start", "--sandbox-funds"]);
    if settling() {
        let purchase = {
            let submission = Purchase::submit(&c, &gateway);
            tokio::pin!(submission);
            loop {
                tokio::select! {
                    result=&mut submission=>break result,
                    _=tokio::time::sleep(Duration::from_secs(10))=>{
                        assert!(connection.heartbeat_node_control("priced-test",&mut node).await.expect("idle heartbeat").is_empty());
                    }
                }
            }
        };
        let (broker, supervisor) = broker(&c.f).await;
        let engine = runtime();
        let worker = run_delivery(
            &c,
            CpuResources {
                connection,
                node_journal: node,
                journal,
                broker,
                supervisor,
            },
            &engine,
        )
        .await;
        purchase.finish(&c).await;
        worker.connection.close();
        gateway.stop().await;
        return;
    }
    let (remote, api, stop, server) = checkout_fixture(&c).await;
    let app = api.router();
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
        let submission = driver.submit(&c, &remote, None);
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
    let (broker, supervisor) = broker(&c.f).await;
    let engine = runtime();
    let mut worker = run_delivery(
        &c,
        CpuResources {
            connection,
            node_journal: node,
            journal,
            broker,
            supervisor,
        },
        &engine,
    )
    .await;
    let (charge, pending, fee, available) = receipt(&c, id, &order).await;
    if let Some(driver) = desktop {
        driver.read_back(&c, None).await;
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
    // The generic upload endpoint and an already-issued read stamp must
    // enforce withdrawal too, even after a new invitation to the same buyer.
    let session = Uuid::new_v4().to_string();
    let cookie = random_secret();
    let csrf = random_secret();
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        VALUES ($1,$2,$3,$4,0,floor(extract(epoch FROM clock_timestamp()))::bigint+600,floor(extract(epoch FROM clock_timestamp()))::bigint+600)")
        .bind(hash_secret(&cookie)).bind(&session).bind(&c.f.user).bind(&csrf).execute(pool).await.expect("buyer fixture");
    let mut headers = axum::http::HeaderMap::new();
    let cookie = format!("{USER_COOKIE}={cookie}");
    headers.insert("cookie", cookie.parse().unwrap());
    headers.insert("origin", c.f.headers["origin"].clone());
    headers.insert("x-csrf-token", csrf.parse().unwrap());
    headers.insert("idempotency-key", "personal-object-test".parse().unwrap());
    let actor =
        c.f.identity
            .artifact_actor(&headers, true)
            .await
            .expect("buyer");
    let original =
        c.f.objects
            .job_result(&actor, &c.f.owner, id)
            .await
            .expect("direct metadata");
    let direct_link = || async {
        let endpoint = format!(
            "/api/v1/owners/{}/uploads/{}/download-authorizations",
            c.f.owner, original.upload_id
        );
        let mut req = Request::post(endpoint)
            .body(Body::from(
                json!({"version_id":original.version_id}).to_string(),
            ))
            .unwrap();
        *req.headers_mut() = headers.clone();
        req.headers_mut()
            .insert("content-type", "application/json".parse().unwrap());
        orange_control_plane::artifacts::http::router(c.f.identity.clone(), c.f.objects.clone())
            .oneshot(req)
            .await
            .unwrap()
            .status()
            .as_u16()
    };
    assert_eq!(direct_link().await, 403);
    let (_, _, stamp) =
        c.f.objects
            .read(
                &actor,
                &c.f.owner,
                &original.upload_id,
                &original.version_id,
            )
            .await
            .expect("read before withdrawal");
    owner.withdraw().await;
    invite(&c, 1000);
    assert_eq!(direct_link().await, 404);
    let links: i64 =
        sqlx::query_scalar("SELECT count(*) FROM artifact_download_grants WHERE artifact_id=$1")
            .bind(&original.artifact_id)
            .fetch_one(pool)
            .await
            .unwrap();
    assert_eq!(links, 0);
    assert!(matches!(
        c.f.objects.job_result(&actor, &c.f.owner, id).await,
        Err(orange_control_plane::artifacts::ArtifactError::NotFound)
    ));
    assert!(matches!(
        c.f.objects.check_read(&actor, &original, &stamp).await,
        Err(orange_control_plane::artifacts::ArtifactError::NotFound)
    ));
    assert!(matches!(
        c.f.objects
            .read(
                &actor,
                &c.f.owner,
                &original.upload_id,
                &original.version_id
            )
            .await,
        Err(orange_control_plane::artifacts::ArtifactError::NotFound)
    ));
    assert_eq!(fetch(&c, &read, &path, false).await.0, 404);
    let bill = call(&c, &token, &format!("assessment/{key}"), None, &Value::Null).await;
    assert_eq!(bill.1["verified"], true);
    if let Some(dir) = std::env::var_os("ORANGE_TEST_PERSONAL_SNAPSHOT") {
        use std::io::Write;
        use std::os::unix::fs::OpenOptionsExt;
        let root = std::path::Path::new(&dir);
        // A second, independently approved order remains accessible. No
        // question, answer or credential enters the test log.
        let (key2, input) = selected(&c, &token, false).await;
        let approval2 = approve_selection(&c, &token, &key2, &input).await;
        let (status, second) = call(&c, &token, "submit", Some(&key2), &approval2).await;
        assert_eq!(status, 200, "second approval");
        let second_id = second["job_id"].as_str().expect("new job");
        assert_ne!(id, second_id);
        worker = run_delivery(&c, worker, &engine).await;
        let live =
            c.f.objects
                .job_result(&actor, &c.f.owner, second_id)
                .await
                .expect("current output");
        let live_path = format!("/api/v1/automation/text-result/orders/{key2}/jobs/{second_id}");
        let (status, answer) = fetch(&c, &read, &live_path, false).await;
        assert_eq!(status, 200);
        let digest = hex::encode(Sha256::digest(answer["text"].as_str().unwrap().as_bytes()));
        let bytes = b"isolated object to retire".to_vec();
        let tmp = CreateUpload {
            upload_id: Uuid::new_v4().to_string(),
            size_bytes: bytes.len().to_string(),
            sha256: hex::encode(Sha256::digest(&bytes)),
            media_type: "application/octet-stream".into(),
        };
        c.f.objects
            .begin_upload(&actor, &c.f.owner, &tmp)
            .await
            .expect("extra input");
        let old =
            c.f.objects
                .put(
                    actor.clone(),
                    c.f.owner.clone(),
                    tmp.upload_id.clone(),
                    tokio_stream::iter(vec![Ok(opendal::Buffer::from(bytes))]),
                )
                .await
                .expect("extra object");
        c.f.objects
            .delete(&actor, &c.f.owner, &old.upload_id)
            .await
            .expect("delete");
        let mut evidence = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(root.join("private-read.json"))
            .expect("isolated read context");
        evidence.write_all(&serde_json::to_vec(&json!({
            "result":read,"cookie":cookie,"old_path":path,"live_path":live_path,
            "old_job":id,"live_job":second_id,"withdrawn":original,"active":live,"deleted":old,"digest":digest
        })).unwrap()).unwrap();
        println!(
            "PERSONAL_OBJECTS active=1 withdrawn=1 deleted=1 stale_stream_stamp=denied signed_links=0"
        );
    }
    worker.connection.close();
    gateway.stop().await;
    println!(
        "PERSONAL_FIRST merchant=loopback initial=0 nodes=0 credited=9000 charge={charge} pending={pending} fee={fee} balance={available} withdrawn_read=denied"
    );
}

async fn issue_card(c: &Case, kind: &str, cost: &str) -> Value {
    use orange_control_plane::payments::vouchers;
    let db = &c.f.d.store;
    let card = vouchers::operator(
        db,
        &["issue".into(), kind.into(), "10".into(), "trial".into()],
    )
    .await
    .unwrap();
    let id = card["voucher_id"].as_str().unwrap();
    vouchers::operator(db, &["activate".into(), id.into(), id.into(), cost.into()])
        .await
        .unwrap();
    card
}

pub(super) async fn redeem_and_budget(c: &mut Case, kind: &str, cost: &str) -> (String, String) {
    use orange_control_plane::payments::vouchers;
    let card = issue_card(c, kind, cost).await;
    let id = card["voucher_id"].as_str().unwrap();
    let (_, token) = grant(c, "checkout:test", "op1", &c.f.user, false).await;
    let market = vouchers::market(c.f.d.store.pool()).await.unwrap().unwrap();
    let req = Request::post("/api/v1/automation/test-checkout/redeem")
        .header("authorization", format!("Bearer {token}"))
        .header("content-type", "application/json")
        .header("x-orange-ledger", market.ledger_header())
        .body(Body::from(
            json!({"code":card["code"],"user_id":c.f.user,"owner_id":c.f.owner}).to_string(),
        ))
        .unwrap();
    let r = vouchers::router(c.f.identity.clone(), true)
        .layer(axum::middleware::from_fn(move |req, next| {
            vouchers::check_unit(Some(market), req, next)
        }))
        .oneshot(req)
        .await
        .unwrap();
    assert_eq!(r.status(), 200);
    let (_, order) = grant(c, "text:order", "ot1", &c.f.user, false).await;
    let budget_request =
        json!({"owner_id":c.f.owner,"user_id":c.f.user,"confirmed":true,"limit":"10000000"});
    let (status, budget) = call(
        c,
        &order,
        "first-budget",
        Some("first-personal-budget"),
        &budget_request,
    )
    .await;
    assert_eq!(status, 200, "{budget}");
    c.budget = budget["root_budget_id"]
        .as_str()
        .expect("new budget")
        .to_owned();
    (id.to_owned(), order)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires an exclusive, unused USD database; run check-personal-order.py --voucher"]
async fn usd_voucher_order() {
    let db = init_usd().await;
    let mut second = setup_priced("client-ab").await;
    sqlx::query("UPDATE nodes SET region_id='jp' WHERE node_id=$1")
        .bind(&second.f.d.node)
        .execute(db.pool())
        .await
        .unwrap();
    let (mut c, gateway, mut connection, mut node, journal, _, _) = trial_fixture().await;
    operator(&["start", "--sandbox-funds"]);
    provision_buyer(&mut c, false).await;
    redeem_and_budget(&mut c, "gift", "0").await;
    let gift: (i64, i64) = sqlx::query_as("SELECT gift,purchased FROM wallets WHERE owner_id=$1")
        .bind(&c.f.owner)
        .fetch_one(db.pool())
        .await
        .unwrap();
    assert_eq!(gift, (10_000_000, 0));
    provision_buyer(&mut c, false).await;
    invite(&c, 1000);
    let opposite: i32 = if expected_fee() == 500 { 0 } else { 500 };
    let wrong=sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        SELECT 'stale-fee',node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,$2 FROM text_prices WHERE price_version=$1")
        .bind(&c.price).bind(opposite).execute(db.pool()).await.unwrap_err();
    assert_eq!(
        wrong.as_database_error().unwrap().code().as_deref(),
        Some("23514")
    );
    let (id, key, job, desktop) = if let Some(path) = std::env::var_os("ORANGE_FIRST_DESKTOP") {
        let card = issue_card(&c, "purchased", "590000").await;
        let app = orange_control_plane::payments::vouchers::router(c.f.identity.clone(), true);
        let mut driver = Desktop::start(&c, path, app).await;
        let (key, job) = {
            let submission = driver.submit_card(&c, card["code"].as_str().unwrap());
            tokio::pin!(submission);
            loop {
                tokio::select! {
                    result=&mut submission=>break result,
                    _=tokio::time::sleep(Duration::from_secs(10))=>{
                        assert!(connection.heartbeat_node_control("priced-test",&mut node).await.unwrap().is_empty());
                    }
                }
            }
        };
        (
            card["voucher_id"].as_str().unwrap().to_owned(),
            key,
            job,
            Some(driver),
        )
    } else {
        let (id, order) = redeem_and_budget(&mut c, "purchased", "590000").await;
        let (key, input) = selected(&c, &order, false).await;
        let approval = approve_selection(&c, &order, &key, &input).await;
        assert_eq!(approval["terms"]["fee_bps"], expected_fee());
        let (status, job) = call(&c, &order, "submit", Some(&key), &approval).await;
        assert_eq!(status, 200, "{job}");
        (id, key, job, None)
    };
    let (broker, supervisor) = broker(&c.f).await;
    let engine = runtime();
    let worker = run_delivery(
        &c,
        CpuResources {
            connection,
            node_journal: node,
            journal,
            broker,
            supervisor,
        },
        &engine,
    )
    .await;
    let job_id = job["job_id"].as_str().unwrap();
    let (pending, _) = verify_card_order(&c, &id, &key, job_id).await;
    if let Some(driver) = desktop {
        driver.read_card(&c).await;
    }
    worker.connection.close();
    gateway.stop().await;
    income::mature(&c, job_id, pending).await;
    income::approve_income(&c, job_id, pending, None).await;
    second.f.user = c.f.d.user.clone();
    second.f.owner = c.f.d.owner.clone();
    spend_income(&mut second, pending).await;
}

fn expected_fee() -> i64 {
    if std::env::var_os("ORANGE_TEST_INDEPENDENT_MARKET").is_some() {
        0
    } else {
        500
    }
}

pub(super) async fn init_usd() -> orange_control_plane::store::Store {
    use orange_control_plane::payments::vouchers;
    let url = std::env::var("ORANGE_TEST_DATABASE_URL").unwrap();
    let endpoint = reqwest::Url::parse(&url).unwrap();
    assert!(
        endpoint.path().starts_with("/orange_trial_")
            && matches!(
                endpoint.host_str(),
                Some("localhost" | "127.0.0.1" | "[::1]")
            )
    );
    let db = orange_control_plane::store::Store::connect(&url)
        .await
        .unwrap();
    db.migrate().await.unwrap();
    let action = if expected_fee() == 0 {
        "init-independent"
    } else {
        "init"
    };
    let init = vouchers::operator(&db, &[action.into()]).await.unwrap();
    assert_eq!(init["fee_bps"], expected_fee());
    assert!(
        sqlx::query("UPDATE personal_usd_sandbox SET market_fee_bps=500-market_fee_bps")
            .execute(db.pool())
            .await
            .is_err()
    );
    db
}

pub(super) async fn verify_card_order(c: &Case, id: &str, key: &str, job: &str) -> (i64, i64) {
    use orange_control_plane::payments::vouchers;
    use orange_control_plane::store::Store;
    let (charge, pending, fee, available) =
        check_lot(c, job, &format!("voucher:{id}"), 10_000_000).await;
    assert_eq!(fee, charge * expected_fee() / 10000);
    assert_eq!(pending, charge - fee);
    let (_, read) = grant(c, "text:result", "oy1", &c.f.user, false).await;
    let path = format!("/api/v1/automation/text-result/orders/{key}/jobs/{job}");
    let (status, reply) = fetch(c, &read, &path, false).await;
    assert_eq!(status, 200);
    assert!(
        reply["text"]
            .as_str()
            .unwrap()
            .to_lowercase()
            .contains("orange")
    );
    let (_, other) = grant(c, "text:result", "oy1", &c.f.d.user, false).await;
    assert!(matches!(fetch(c, &other, &path, false).await.0, 403 | 404));
    let request = Uuid::new_v4().to_string();
    let refund = (available / 10_000).to_string();
    let db = &c.f.d.store;
    let hold = ["hold".into(), id.into(), request.clone(), refund.clone()];
    assert_eq!(
        vouchers::operator(db, &hold).await.unwrap()["state"],
        "held"
    );
    let checker_url = std::env::var("ORANGE_VOUCHER_CHECKER_URL").unwrap();
    let checker = Store::connect_development(&checker_url).await.unwrap();
    let finish = [
        "finish".into(),
        id.into(),
        request,
        refund.clone(),
        "succeeded".into(),
        "return_1".into(),
    ];
    assert!(vouchers::operator(db, &finish).await.is_err());
    for _ in 0..2 {
        assert_eq!(
            vouchers::operator(&checker, &finish).await.unwrap()["state"],
            "succeeded"
        );
    }
    let audit = vouchers::operator(db, &["report".into(), "trial".into()])
        .await
        .unwrap();
    assert_eq!(audit["mismatches"], 0);
    assert_eq!(audit["market_fee_bps"], expected_fee());
    assert_eq!(audit["spent"], charge.to_string());
    assert_eq!(audit["available"], (available % 10_000).to_string());
    assert_eq!(audit["job_held"], "0");
    assert_eq!(audit["refund_held"], "0");
    println!(
        "USD_MICROS initial=10000000 charge={charge} fee={fee} pending={pending} available={available} held=0 result=read cross_owner=denied refund_cents={refund} audit={audit}"
    );
    (pending, charge)
}

async fn spend_income(c: &mut Case, earned: i64) {
    let pool = c.f.d.store.pool();
    let rate = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit)
        SELECT $1,node_id,execution_profile_id,meter_profile_digest,400,1200,output_limit FROM text_prices WHERE price_version=$2")
        .bind(&rate).bind(&c.price).execute(pool).await.unwrap();
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let root = PathBuf::from(std::env::var("ORANGE_WORKER_TLS_DIR").unwrap());
    let mut node = NodeJournal::open(&root.join("second-node.sqlite"), c.f.d.node.clone()).unwrap();
    let mut journal =
        ExecutionJournal::open(&root.join("second-exec.sqlite"), c.f.d.node.clone()).unwrap();
    let connection = ControlConnection::connect_managed_cpu(
        worker_config(&gateway, &c.f.d),
        &mut node,
        &mut journal,
        true,
    )
    .await
    .unwrap();
    operator(&[
        "list-node",
        "--provider",
        &c.f.d.owner,
        "--node",
        &c.f.d.node,
        "--price-version",
        &rate,
        "--max-jobs",
        "1",
        "--max-credits",
        "1000",
        "--hours",
        "1",
    ]);
    let (_, order) = grant(c, "text:order", "ot1", &c.f.user, false).await;
    let req = json!({"owner_id":c.f.owner,"user_id":c.f.user,"confirmed":true,"limit":earned.to_string()});
    let (status, budget) = call(
        c,
        &order,
        "first-budget",
        Some("first-personal-budget"),
        &req,
    )
    .await;
    assert_eq!(status, 200, "{budget}");
    c.budget = budget["root_budget_id"].as_str().unwrap().to_string();
    let (key, request) = selected(c, &order, true).await;
    let approval = approve_selection(c, &order, &key, &request).await;
    assert_eq!(approval["terms"]["fee_bps"], expected_fee());
    assert_eq!(
        approval["hold"],
        json!({"gift":"0","earned":approval["terms"]["quote"]["max_amount"],"purchased":"0"})
    );
    let (status, job) = call(c, &order, "submit", Some(&key), &approval).await;
    assert_eq!(status, 200, "{job}");
    let (broker, supervisor) = broker(&c.f).await;
    let engine = runtime();
    let worker = run_delivery(
        c,
        CpuResources {
            connection,
            node_journal: node,
            journal,
            broker,
            supervisor,
        },
        &engine,
    )
    .await;
    let (charge,remaining,held,verified):(i64,i64,i64,bool)=sqlx::query_as(
        "SELECT r.charge,w.earned,w.reserved_earned,r.verified FROM personal_trial_receipts r JOIN wallets w ON w.owner_id=r.buyer WHERE r.job_id=$1")
        .bind(job["job_id"].as_str().unwrap()).fetch_one(pool).await.unwrap();
    assert!(verified && charge > 0);
    assert_eq!((remaining, held), (earned - charge, 0));
    println!("USD_EARNINGS verified_release={earned} spent={charge} left={remaining} held=0");
    worker.connection.close();
    gateway.stop().await;
}
