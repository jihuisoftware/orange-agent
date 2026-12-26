//! A local Stripe protocol double only. No card data, provider credentials or external requests.
#[path = "support/stripe_merchant.rs"]
mod merchant;
use axum::{
    Router,
    body::{Body, to_bytes},
    http::Request,
};
use orange_control_plane::{
    auth::{
        hash_secret,
        users::{UserIdentity, UserOidcConfig},
    },
    payments::{Payments, Sandbox},
    store::Store,
};
use serde_json::{Value, json};
use std::sync::atomic::Ordering;
use tower::ServiceExt;
use uuid::Uuid;
const BASE: &str = "/api/v1/automation/test-checkout";

fn uid() -> String {
    Uuid::new_v4().to_string()
}

async fn db() -> Store {
    let url = std::env::var("ORANGE_TEST_DATABASE_URL").expect("owned personal checkout DB");
    let parsed = reqwest::Url::parse(&url).expect("database URL");
    assert!(
        matches!(parsed.host_str(), Some("127.0.0.1" | "localhost"))
            && parsed.path().starts_with("/orange_personal_checkout_")
    );
    let db = Store::connect(&url).await.expect("local PostgreSQL");
    db.migrate().await.expect("personal migrations");
    sqlx::query(
        "INSERT INTO test_credit_offers VALUES($1,'dev-pack','price_devUnits','usd',500,9000,true)",
    )
    .bind(merchant::MERCHANT)
    .execute(db.pool())
    .await
    .expect("approved sandbox offer");
    db
}
async fn app(db: &Store, addr: std::net::SocketAddr) -> Router {
    checkout_server(db, addr).await.0
}
async fn checkout_server(db: &Store, addr: std::net::SocketAddr) -> (Router, Payments) {
    let cfg: UserOidcConfig = serde_json::from_slice(
        &std::fs::read(std::env::var("ORANGE_TEST_USER_CONFIG_FILE").expect("fixture path"))
            .expect("read"),
    )
    .expect("config");
    assert!(cfg.issuer.starts_with("http://127.0.0.1:") && cfg.environment == "dev");
    let identity = UserIdentity::discover(db.pool().clone(), cfg)
        .await
        .expect("local OIDC discovery");
    let p = Payments::new(
        identity.clone(),
        Sandbox::loopback_fixture(merchant::config(), addr).expect("loopback merchant"),
    );
    (
        p.router()
            .merge(orange_control_plane::auth::routes::router(identity)),
        p,
    )
}
struct Buyer {
    owner: String,
    user: String,
    token: String,
    grant: String,
}
impl Buyer {
    async fn new(db: &Store) -> Self {
        let owner = uid();
        let user = uid();
        let session = uid();
        let grant = uid();
        let token = format!("op1.{grant}.{}", hash_secret(&uid()));
        let pool = db.pool();
        sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
            .bind(&owner)
            .execute(pool)
            .await
            .expect("owner");
        sqlx::query("INSERT INTO wallets(owner_id) VALUES($1)")
            .bind(&owner)
            .execute(pool)
            .await
            .expect("wallet");
        sqlx::query("INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES($1,'personal-checkout',$1,$2)").bind(&user).bind(&owner).execute(pool).await.expect("buyer");
        sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
            SELECT $1,$2,$3,$4,t,t+800,t+900 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
            .bind(hash_secret(&uid())).bind(&session).bind(&user).bind(uid()).execute(pool).await.expect("session");
        sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
            VALUES ($1::text::uuid,$2,$3,$4,$5,floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,'checkout:test')")
            .bind(&grant).bind(session).bind(&user).bind(&owner).bind(hash_secret(&token)).execute(pool).await.expect("pairing");
        sqlx::query("INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
            SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-180,expires_unix+400,desktop_scope FROM personal_job_pairings WHERE pairing_id=$1::text::uuid")
            .bind(&grant).execute(pool).await.expect("grant");
        Self {
            owner,
            user,
            token,
            grant,
        }
    }
    fn intent(&self, id: &str, action: &str) -> Value {
        json!({"user_id":self.user,"owner_id":self.owner,"merchant_id":merchant::MERCHANT,"order_id":id,
            "offer":{"offer_id":"dev-pack","currency":"usd","amount_minor":"500","microcredits":"9000"},"action":action})
    }
    async fn call(&self, app: &Router, path: &str, body: Value, expected: u16) -> Value {
        self.request(app, path, body, expected, false).await
    }
    async fn request(
        &self,
        app: &Router,
        path: &str,
        body: Value,
        expected: u16,
        usd: bool,
    ) -> Value {
        let mut req = Request::builder()
            .uri(format!("{BASE}/{path}"))
            .header("authorization", format!("Bearer {}", self.token));
        if usd {
            req = req.header("x-orange-ledger", "usd-micro-v1");
        }
        if !body.is_null() {
            req = req
                .method("POST")
                .header("content-type", "application/json")
                .header("idempotency-key", body["order_id"].as_str().expect("id"));
        }
        let res = app
            .clone()
            .oneshot(req.body(Body::from(body.to_string())).expect("request"))
            .await
            .expect("router");
        let status = res.status().as_u16();
        assert!(
            res.headers()["cache-control"]
                .to_str()
                .expect("cache control")
                .contains("no-store")
        );
        let bytes = to_bytes(res.into_body(), 65536).await.expect("bounded");
        assert_eq!(status, expected, "{path}");
        assert!(!String::from_utf8_lossy(&bytes).contains(&self.token));
        if path.starts_with("return") {
            assert!(!String::from_utf8_lossy(&bytes).contains("forged"));
            return Value::Null;
        }
        serde_json::from_slice(&bytes).expect("JSON")
    }
    async fn credits(&self, db: &Store) -> i64 {
        sqlx::query_scalar("SELECT purchased FROM wallets WHERE owner_id=$1")
            .bind(&self.owner)
            .fetch_one(db.pool())
            .await
            .expect("credits")
    }
}

#[tokio::test]
async fn desktop_checkout_single_dispatch_receipt_and_revocation() {
    let db = db().await;
    let (p, addr, stop, server) = merchant::start().await;
    let app = app(&db, addr).await;
    let b = Buyer::new(&db).await;
    let other = Buyer::new(&db).await;
    let catalog = b.call(&app, "catalog", Value::Null, 200).await;
    assert_eq!(catalog["test_mode"], true);
    assert_eq!(catalog["owner_id"], b.owner);
    assert_eq!(catalog["offers"][0]["microcredits"], "9000");
    assert_eq!(catalog["orders"], json!([]));
    let mut wrong = Buyer::new(&db).await;
    wrong.token = wrong.token.replace("op1.", "ot1.");
    wrong.call(&app, "catalog", Value::Null, 401).await;
    let id = uid();
    let read = format!("orders/{id}");
    let open = format!("{read}/session");
    let reconcile = format!("{read}/reconcile");
    let create = b.intent(&id, "create");
    let mut altered = create.clone();
    altered["offer"]["amount_minor"] = json!("1");
    b.call(&app, "orders", altered, 409).await;
    let mut unsafe_field = create.clone();
    unsafe_field["paid"] = json!(true);
    b.call(&app, "orders", unsafe_field, 422).await;
    other.call(&app, "orders", create.clone(), 403).await;
    b.call(&app, &read, Value::Null, 404).await;
    let created = b.call(&app, "orders", create.clone(), 201).await;
    assert_eq!(created["state"], "created");
    assert_eq!(b.call(&app, "orders", create, 201).await, created);
    other.call(&app, &read, Value::Null, 404).await;
    other
        .call(&app, &open, other.intent(&id, "open"), 404)
        .await;
    b.call(&app, &open, b.intent(&id, "cancel"), 422).await;
    let mut switched = b.intent(&id, "open");
    switched["offer"]["microcredits"] = json!("99000");
    b.call(&app, &open, switched, 409).await;
    assert_eq!(p.posts.load(Ordering::SeqCst), 0);
    let _ = tokio::join!(
        b.call(&app, &open, b.intent(&id, "open"), 200),
        b.call(&app, &open, b.intent(&id, "open"), 200)
    );
    let current = b.call(&app, &read, Value::Null, 200).await;
    assert_eq!(current["state"], "open");
    assert_eq!(p.posts.load(Ordering::SeqCst), 1);
    let history = b.call(&app, "catalog", Value::Null, 200).await;
    assert_eq!(history["orders"][0]["order_id"], id);
    assert_eq!(history["orders"][0]["checkout_url"], Value::Null);
    b.call(
        &app,
        "return?success=true&session_id=forged&amount=99999",
        Value::Null,
        200,
    )
    .await;
    assert_eq!(b.call(&app, &read, Value::Null, 200).await["state"], "open");
    assert_eq!(b.credits(&db).await, 0);
    p.mode.store(5, Ordering::SeqCst);
    b.call(&app, &reconcile, b.intent(&id, "reconcile"), 409)
        .await;
    assert_eq!(b.credits(&db).await, 0);
    p.mode.store(0, Ordering::SeqCst);
    for _ in 0..2 {
        let result = b
            .call(&app, &reconcile, b.intent(&id, "reconcile"), 200)
            .await;
        assert_eq!(result["state"], "credited");
        assert!(result["checkout_url"].is_null());
        assert_eq!(b.credits(&db).await, 9000);
    }
    let cancelled = uid();
    b.call(&app, "orders", b.intent(&cancelled, "create"), 201)
        .await;
    b.call(
        &app,
        &format!("orders/{cancelled}/cancel"),
        b.intent(&cancelled, "cancel"),
        200,
    )
    .await;
    assert_eq!(
        b.call(
            &app,
            &format!("orders/{cancelled}/session"),
            b.intent(&cancelled, "open"),
            200
        )
        .await["state"],
        "cancelled"
    );
    p.mode.store(1, Ordering::SeqCst);
    let lost = uid();
    b.call(&app, "orders", b.intent(&lost, "create"), 201).await;
    for _ in 0..2 {
        let v = b
            .call(
                &app,
                &format!("orders/{lost}/session"),
                b.intent(&lost, "open"),
                200,
            )
            .await;
        assert_eq!(v["state"], "unknown");
        assert!(v["checkout_url"].is_null());
    }
    assert_eq!(p.posts.load(Ordering::SeqCst), 2);
    assert_eq!(other.credits(&db).await, 0);
    assert_eq!(b.credits(&db).await, 9000);
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(&b.grant)
        .execute(db.pool())
        .await
        .expect("revoke");
    b.call(&app, &read, Value::Null, 401).await;
    b.call(&app, &reconcile, b.intent(&id, "reconcile"), 401)
        .await;
    assert_eq!(b.credits(&db).await, 9000);
    assert_eq!(p.refunds.posts.load(Ordering::SeqCst), 0);
    stop.send(()).expect("stop merchant");
    server.await.expect("join");
    println!(
        "personal_checkout: concurrent_posts=1 unknown_posts=1 forged_return_credit=0 credited_once=9000 revoked=denied"
    );
}

/// The executable under test serves the real personal router and protocol
/// adapter. Only the external merchant is substituted, on an ephemeral port.
#[cfg(feature = "personal-checkout-ui-tests")]
#[tokio::test]
async fn desktop_checkout_flutter_local_merchant() {
    use std::{path::PathBuf, time::Duration};
    let work =
        PathBuf::from(std::env::var_os("ORANGE_CHECKOUT_FIXTURE_DIR").expect("private driver"));
    assert!(work.is_absolute() && work.is_dir() && !work.is_symlink());
    let db = db().await;
    let (p, addr, stop, server) = merchant::start().await;
    let router = app(&db, addr).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("local control plane");
    let port = listener.local_addr().expect("port").port();
    let serving =
        tokio::spawn(async move { axum::serve(listener, router).await.expect("private server") });
    std::fs::write(work.join("port.tmp"), port.to_string()).expect("write port");
    std::fs::rename(work.join("port.tmp"), work.join("port")).expect("publish port");
    tokio::time::timeout(Duration::from_secs(300), async {
        while !work.join("verified").exists() {
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await
    .expect("desktop validation deadline");
    assert_eq!(p.posts.load(Ordering::SeqCst), 1);
    assert_eq!(p.refunds.posts.load(Ordering::SeqCst), 0);
    let (orders, credited): (i64, i64) = sqlx::query_as(
        "SELECT count(*),count(*) FILTER(WHERE state='credited') FROM test_checkout_orders",
    )
    .fetch_one(db.pool())
    .await
    .expect("checkout facts");
    assert_eq!((orders, credited), (1, 1));
    let credits: i64 = sqlx::query_scalar(
        "SELECT purchased FROM wallets JOIN test_checkout_orders USING(owner_id)",
    )
    .fetch_one(db.pool())
    .await
    .expect("one wallet");
    assert_eq!(credits, 9000);
    let active: i64 =
        sqlx::query_scalar("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")
            .fetch_one(db.pool())
            .await
            .expect("active grants");
    assert_eq!(active, 0);
    serving.abort();
    assert!(serving.await.expect_err("stopped router").is_cancelled());
    stop.send(()).expect("stop");
    server.await.expect("merchant");
    println!("flutter_checkout: posts=1 orders=1 credited=9000 active_grants=0");
}

#[cfg(feature = "personal-checkout-ui-tests")]
#[path = "personal_checkout/funds_interactions.rs"]
mod funds_interactions;
#[path = "support/payment_webhook.rs"]
mod payment_webhook;

#[tokio::test]
async fn regional_catalog_and_yen_snapshot() {
    let db = db().await;
    let pool = db.pool();
    let (p, addr, stop, server) = merchant::start().await;
    let (app, api) = checkout_server(&db, addr).await;
    let b = Buyer::new(&db).await;
    let other = Buyer::new(&db).await;
    let merchant = merchant::MERCHANT;
    sqlx::query("INSERT INTO personal_test_merchants VALUES($1,'demo_shop','stripe_test','hosted_inference',true)")
        .bind(merchant).execute(pool).await.expect("enable isolated merchant");
    let catalog = || async { b.call(&app, "catalog", Value::Null, 200).await };
    assert_eq!(catalog().await["offers"], json!([]));
    let mut japan = Value::Null;
    // Test vectors, not live exchange rates. All figures are integer minor units.
    for (region, unit, total, num, den, tax, fee) in [
        ("us", "usd", 500_i64, 1_i64, 1_i64, 0_i64, 0_i64),
        ("eu", "eur", 451, 901, 1000, 0, 0),
        ("cn", "cny", 3600, 72, 10, 0, 0),
        ("hk", "hkd", 3900, 78, 10, 0, 0),
        ("sg", "sgd", 675, 135, 100, 0, 0),
        ("jp", "jpy", 500, 9, 10, 40, 10),
    ] {
        let sku = if region == "us" {
            "dev-pack".into()
        } else {
            format!("sandbox-{region}")
        };
        if region != "us" {
            let item = if region == "jp" {
                "price_devYen".to_owned()
            } else {
                format!("price_fixture{region}")
            };
            sqlx::query("INSERT INTO test_credit_offers VALUES($1,$2,$3,$4,$5,9000,true)")
                .bind(merchant)
                .bind(&sku)
                .bind(item)
                .bind(unit)
                .bind(total)
                .execute(pool)
                .await
                .expect("region offer");
        }
        sqlx::query(
            "INSERT INTO personal_test_tariffs
           SELECT $1,$2,'pack9000',$3,$4,500,'fixture_v1',$5,$6,$7,$8,t-60,t+600
             FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x",
        )
        .bind(merchant)
        .bind(&sku)
        .bind(region)
        .bind(unit)
        .bind(num)
        .bind(den)
        .bind(tax)
        .bind(fee)
        .execute(pool)
        .await
        .expect("approved exact price");
        sqlx::query(
            "INSERT INTO personal_test_billing_regions VALUES($1,$2,$3)
                    ON CONFLICT(owner_id,merchant_id) DO UPDATE SET region=excluded.region",
        )
        .bind(&b.owner)
        .bind(merchant)
        .bind(region)
        .execute(pool)
        .await
        .expect("billing fixture");
        let view = catalog().await;
        let rows = view["offers"].as_array().expect("offers");
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["currency"], unit);
        assert_eq!(rows[0]["amount_minor"], total.to_string());
        assert_eq!(rows[0]["regional"]["region"], region);
        if region == "jp" {
            japan = rows[0].clone();
        }
    }
    assert_eq!(
        other.call(&app, "catalog", Value::Null, 200).await["offers"],
        json!([])
    );
    let order = uid();
    let request = |buyer: &Buyer, id: &str, action: &str| {
        let mut req = buyer.intent(id, action);
        req["offer"] = japan.clone();
        req
    };
    // A quote may expire while the customer is deciding whether to
    // open a hosted test session. An expired draft is still readable.
    sqlx::query(
        "INSERT INTO test_credit_offers VALUES($1,'short-pack','price_short','jpy',500,9000,true)",
    )
    .bind(merchant)
    .execute(pool)
    .await
    .expect("short SKU");
    sqlx::query("INSERT INTO personal_test_tariffs SELECT $1,'short-pack','short','jp','jpy',500,
        'fixture_v2',1,1,0,0,t-5,t+3 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
        .bind(merchant).execute(pool).await.expect("short expiry");
    let short = catalog().await["offers"]
        .as_array()
        .expect("scoped catalogue")
        .iter()
        .find(|item| item["offer_id"] == "short-pack")
        .expect("live short offer")
        .clone();
    let short_order = uid();
    let mut draft = request(&b, &short_order, "create");
    draft["offer"] = short.clone();
    b.call(&app, "orders", draft.clone(), 201).await;
    let deadline: i64 = short["regional"]["expires_unix"]
        .as_str()
        .expect("expiry")
        .parse()
        .expect("seconds");
    sqlx::query("SELECT pg_sleep(greatest(0,least(3.1,$1::bigint-extract(epoch FROM clock_timestamp())+0.02))::float8)")
        .bind(deadline).execute(pool).await.expect("wait for test expiry");
    draft["action"] = json!("open");
    b.call(&app, &format!("orders/{short_order}/session"), draft, 409)
        .await;
    let expired = b
        .call(&app, &format!("orders/{short_order}"), Value::Null, 200)
        .await;
    assert_eq!(expired["state"], "created");
    assert_eq!(expired["offer"], short);
    assert_eq!(p.posts.load(Ordering::SeqCst), 0);
    assert_eq!(catalog().await["offers"], json!([japan.clone()]));
    let mut altered = request(&b, &order, "create");
    altered["offer"]["regional"]["fx_fee_minor"] = json!("9");
    b.call(&app, "orders", altered, 409).await;
    other
        .call(&app, "orders", request(&other, &uid(), "create"), 409)
        .await;
    b.call(&app, "orders", request(&b, &order, "create"), 201)
        .await;
    let enabled = async |state| {
        sqlx::query("UPDATE personal_test_merchants SET active=$1")
            .bind(state)
            .execute(pool)
            .await
            .expect("test merchant policy");
    };
    enabled(false).await;
    assert_eq!(catalog().await["offers"], json!([]));
    let open = format!("orders/{order}/session");
    b.call(&app, &open, request(&b, &order, "open"), 409).await;
    assert_eq!(p.posts.load(Ordering::SeqCst), 0);
    enabled(true).await;
    p.mode.store(8, Ordering::SeqCst);
    b.call(&app, &open, request(&b, &order, "open"), 200).await;
    enabled(false).await;
    sqlx::query("UPDATE personal_test_billing_regions SET region='us' WHERE owner_id=$1")
        .bind(&b.owner)
        .execute(pool)
        .await
        .expect("change billing region after dispatch");
    for _ in 0..2 {
        let paid = b
            .call(
                &app,
                &format!("orders/{order}/reconcile"),
                request(&b, &order, "reconcile"),
                200,
            )
            .await;
        assert_eq!(paid["state"], "credited");
        assert_eq!(paid["offer"], japan);
    }
    assert_eq!(b.credits(&db).await, 9000);
    assert_eq!(catalog().await["orders"][0]["offer"], japan);
    assert_eq!(p.posts.load(Ordering::SeqCst), 1);
    assert_eq!(other.credits(&db).await, 0);
    let facts: (String, i64) = sqlx::query_as(
        "SELECT currency,amount_minor FROM test_credit_fulfillments WHERE order_id=$1",
    )
    .bind(&order)
    .fetch_one(pool)
    .await
    .expect("fulfillment");
    assert_eq!(facts, ("jpy".into(), 500));
    exercise_hold(&db, &app, &b, &other, &order).await;
    interrupted_statement(&db, &api).await;
    // A signed chargeback is not permission to claw back the buyer's credits.
    // A query in the wrong currency cannot release the restriction either.
    *p.disputed_order.lock().expect("original charge") = Some(order.clone());
    let ts =
        sqlx::query_scalar::<_, i64>("SELECT floor(extract(epoch FROM clock_timestamp()))::bigint")
            .fetch_one(pool)
            .await
            .expect("clock");
    let mut notice = json!({"id":"evt_personal_dispute","object":"event","livemode":false,"type":"charge.dispute.created",
        "data":{"object":{"object":"dispute","id":"dp_personal","charge":format!("ch_{}",order.replace('-', ""))}}});
    use payment_webhook::webhook;
    assert_eq!(
        webhook(&app, &notice, merchant::SIGNING, ts, true).await,
        403
    );
    assert_eq!(catalog().await["spending_paused"], false);
    for _ in 0..2 {
        assert_eq!(
            webhook(&app, &notice, merchant::SIGNING, ts, false).await,
            204
        );
    }
    let paused = catalog().await;
    assert_eq!(paused["spending_paused"], true);
    assert_eq!(paused["restricted_orders"], json!([order]));
    assert!(!paused.to_string().contains("dp_personal"));
    let isolated = other.call(&app, "catalog", Value::Null, 200).await;
    assert_eq!(isolated["spending_paused"], false);
    assert_eq!(isolated["restricted_orders"], json!([]));
    assert_eq!(
        b.call(&app, &format!("orders/{order}"), Value::Null, 200)
            .await["state"],
        "credited"
    );
    p.mode.store(0, Ordering::SeqCst);
    assert!(
        api.process_dispute()
            .await
            .expect("conflicting USD response")
    );
    assert_eq!(catalog().await["spending_paused"], true);
    // Preserve what the merchant reported, independently of local validation.
    let mismatch:(String,String,String)=sqlx::query_as("SELECT w.state,o.state,o.currency
        FROM test_dispute_work w JOIN test_dispute_observations o USING(merchant_id,dispute_id,generation)
        WHERE w.order_id=$1").bind(&order).fetch_one(pool).await.expect("review decision and raw observation");
    assert_eq!(
        mismatch,
        ("review_required".into(), "won".into(), "usd".into())
    );
    p.mode.store(8, Ordering::SeqCst);
    notice["id"] = json!("evt_personal_resolution");
    notice["type"] = json!("charge.dispute.closed");
    assert_eq!(
        webhook(&app, &notice, merchant::SIGNING, ts, false).await,
        204
    );
    assert!(api.process_dispute().await.expect("matched JPY response"));
    let released = catalog().await;
    assert_eq!(released["spending_paused"], false);
    assert_eq!(released["restricted_orders"], json!([]));
    let facts: (i64, i64, i64, i64) = sqlx::query_as(
        "SELECT notified,verified,
        (SELECT count(*) FROM test_dispute_observations WHERE state='won' AND currency='jpy'),
        (SELECT count(*) FROM test_credit_fulfillments) FROM test_dispute_work WHERE order_id=$1 AND state='won'",
    )
    .bind(&order)
    .fetch_one(pool)
    .await
    .expect("immutable dispute history");
    assert_eq!(facts, (2, 2, 1, 1));
    assert_eq!(b.credits(&db).await, 9000);
    assert_eq!(p.posts.load(Ordering::SeqCst), 1);
    println!(
        "PERSONAL_DISPUTE forged=denied duplicate=ignored wrong_currency=paused verified=won other_owner=isolated credits=9000"
    );
    assert!(p.refunds.records.lock().expect("test refunds").is_empty());
    stop.send(()).expect("stop merchant");
    server.await.expect("fixture shutdown");
    println!(
        "PERSONAL_REGIONS regions=6 unassigned=0 jpy_minor=500 posts=1 snapshot=true expired=denied"
    );
}

async fn refund_session(db: &Store, b: &Buyer) -> String {
    let grant = uid();
    let token = format!("or1.{grant}.{}", hash_secret(&uid()));
    let session = uid();
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        SELECT $1,$2,$3,$4,t,t+800,t+900 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
        .bind(hash_secret(&uid())).bind(&session).bind(&b.user).bind(uid()).execute(db.pool()).await.expect("refund session");
    sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
        VALUES ($1::text::uuid,$2,$3,$4,$5,floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,'refund:test')")
        .bind(&grant).bind(session).bind(&b.user).bind(&b.owner).bind(hash_secret(&token)).execute(db.pool()).await.expect("dedicated refund approval");
    sqlx::query("INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
        SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-180,expires_unix+400,desktop_scope FROM personal_job_pairings WHERE pairing_id=$1::text::uuid")
        .bind(&grant).execute(db.pool()).await.expect("refund grant");
    token
}
async fn exercise_hold(db: &Store, app: &Router, b: &Buyer, other: &Buyer, order: &str) {
    let token = refund_session(db, b).await;
    let unrelated = refund_session(db, other).await;
    let call = async |auth: &str, suffix: &str, body: &Value, status: u16| {
        let mut r = Request::builder()
            .uri(format!("/api/v1/automation/test-refunds/{order}{suffix}"))
            .header("authorization", format!("Bearer {auth}"));
        if !body.is_null() {
            r = r
                .method("POST")
                .header("content-type", "application/json")
                .header(
                    "idempotency-key",
                    body["refund_id"].as_str().expect("refund id"),
                );
        }
        let response = app
            .clone()
            .oneshot(r.body(Body::from(body.to_string())).expect("request"))
            .await
            .expect("response");
        let code = response.status().as_u16();
        let bytes = to_bytes(response.into_body(), 16384)
            .await
            .expect("bounded");
        let value: Value = serde_json::from_slice(&bytes).expect("response");
        assert_eq!(code, status, "{value}");
        value
    };
    call(&b.token, "", &Value::Null, 401).await;
    call(&unrelated, "", &Value::Null, 404).await;
    call(&token, "?amount_minor=501", &Value::Null, 409).await;
    let view = call(&token, "?amount_minor=100", &Value::Null, 200).await;
    assert_eq!(view["held_microcredits"], "1800");
    assert_eq!(view["maximum_minor"], "500");
    let id = uid();
    let req = json!({"action":"request","order_id":order,"user_id":b.user,"owner_id":b.owner,"currency":"jpy",
        "amount_minor":"100","held_microcredits":"1800","confirmed":true,"basis":view["basis"],"refund_id":id});
    let mut forged = req.clone();
    forged["held_microcredits"] = "1".into();
    call(&token, "", &forged, 409).await;
    assert_eq!(b.credits(db).await, 9000);
    let (a, c) = tokio::join!(call(&token, "", &req, 201), call(&token, "", &req, 201));
    assert_eq!(a, c);
    assert_eq!(a["state"], "held");
    assert_eq!(b.credits(db).await, 7200);
    let frozen = call(&token, "", &Value::Null, 200).await;
    assert_eq!(frozen["maximum_minor"], "0");
    assert_eq!(frozen["latest"], a);
    let mut cancel = req.clone();
    cancel["action"] = "cancel".into();
    cancel["basis"] = frozen["basis"].clone();
    for _ in 0..2 {
        let reply = call(&token, "", &cancel, 200).await;
        assert_eq!(reply["state"], "cancelled");
    }
    assert_eq!(call(&token, "", &req, 201).await["state"], "cancelled");
    let mut stale = req.clone();
    stale["refund_id"] = uid().into();
    call(&token, "", &stale, 409).await;
    assert_eq!(b.credits(db).await, 9000);
    let facts: (i64, i64, i64, i64, i64) = sqlx::query_as(
        "SELECT l.available,l.refund_held,w.reserved_purchased,
        (SELECT count(*) FROM test_refund_orders WHERE order_id=$1),
        (SELECT count(*) FROM test_refund_receipts WHERE refund_id=$2 AND outcome='cancelled')
        FROM test_purchase_lots l JOIN wallets w USING(owner_id) WHERE l.order_id=$1",
    )
    .bind(order)
    .bind(id)
    .fetch_one(db.pool())
    .await
    .expect("restored original lot");
    assert_eq!(facts, (9000, 0, 0, 1, 1));
    println!(
        "PERSONAL_REFUND held=1800 released=1800 duplicate=original stale=denied merchant_dispatch=0"
    );
}

// Resume an expired statement claim. Only the reporting window is injected.
// No ledger entries or merchant records are backdated, and no wall-clock
// day or external provider settlement is claimed.
async fn interrupted_statement(db: &Store, api: &Payments) {
    let pool = db.pool();
    let run = uid();
    let merchant = merchant::MERCHANT;
    sqlx::query("INSERT INTO test_statement_runs(run_id,merchant_id,from_unix,until_unix)
        SELECT $1,$2,t-86400,t FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint+60 AS t) x")
        .bind(&run).bind(merchant).execute(pool).await.expect("synthetic cutoff");
    sqlx::query(
        "INSERT INTO test_statement_sync(merchant_id,run_id,claim_until)
        VALUES($1,$2,clock_timestamp()-interval '1 second')",
    )
    .bind(merchant)
    .bind(&run)
    .execute(pool)
    .await
    .expect("expired claim");
    for _ in 0..4 {
        assert!(api.scan_statement_page().await.expect("bounded scan"));
    }
    assert!(!api.scan_statement_page().await.expect("already sealed"));
    let report: Value = sqlx::query_scalar(
        "SELECT report FROM test_statement_runs WHERE run_id=$1 AND completed_at IS NOT NULL",
    )
    .bind(&run)
    .fetch_one(pool)
    .await
    .expect("complete statement");
    let external = &report["merchant_statement_by_settlement_currency"];
    let internal = &report["local_business_by_original_currency"];
    assert_eq!(external.as_array().expect("invoice").len(), 1);
    assert_eq!(internal.as_array().expect("purchases").len(), 1);
    assert_eq!(external[0]["currency"], "jpy");
    assert_eq!(external[0]["gross_minor"], "500");
    assert_eq!(external[0]["fee_minor"], "15");
    assert_eq!(external[0]["net_minor"], "485");
    assert_eq!(internal[0]["currency"], "jpy");
    assert_eq!(internal[0]["flow"], "purchase");
    assert_eq!(internal[0]["original_minor"], "500");
    assert_eq!(internal[0]["purchased_bucket_change"], "9000");
    assert_eq!(report["observed_scan_issues"], "0");
    println!(
        "PERSONAL_STATEMENT cutoff=fixture claim=recovered currency=jpy gross=500 fee=15 net=485 purchased=9000 discrepancies=0"
    );
}

#[tokio::test]
async fn personal_usd_voucher_is_atomic_and_owner_bound() {
    use orange_control_plane::payments::vouchers;
    let url = std::env::var("ORANGE_TEST_DATABASE_URL").expect("owned personal checkout DB");
    let parsed = reqwest::Url::parse(&url).unwrap();
    assert!(
        matches!(parsed.host_str(), Some("127.0.0.1" | "localhost"))
            && parsed.path().starts_with("/orange_personal_checkout_")
    );
    let db = Store::connect(&url).await.unwrap();
    let cli = |args: &[&str]| {
        std::process::Command::new(env!("CARGO_BIN_EXE_orange-user-api"))
            .env("ORANGE_ENV", "development")
            .env("DATABASE_URL", &url)
            .arg("--usd-sandbox")
            .args(args)
            .output()
            .expect("sandbox CLI")
    };
    assert!(cli(&["init"]).status.success());
    assert!(!cli(&["init"]).status.success());
    assert!(!cli(&["init-independent"]).status.success());
    assert_eq!(
        vouchers::market(db.pool()).await.unwrap(),
        Some(vouchers::Market::Official)
    );
    let cfg: UserOidcConfig = serde_json::from_slice(
        &std::fs::read(std::env::var("ORANGE_TEST_USER_CONFIG_FILE").unwrap()).unwrap(),
    )
    .unwrap();
    assert!(cfg.issuer.starts_with("http://127.0.0.1:") && cfg.environment == "dev");
    let identity = UserIdentity::discover(db.pool().clone(), cfg)
        .await
        .unwrap();
    let app =
        vouchers::router(identity.clone(), true).layer(axum::middleware::from_fn(|req, next| {
            vouchers::check_unit(Some(vouchers::Market::Official), req, next)
        }));
    let buyer = Buyer::new(&db).await;
    let other = Buyer::new(&db).await;
    let issue = |kind: &str| vec!["issue".into(), kind.into(), "10".into(), "batch1".into()];
    let issued = cli(&["issue", "purchased", "10", "batch1"]);
    assert!(issued.status.success());
    let paid: Value = serde_json::from_slice(&issued.stdout).expect("card receipt");
    let gift = vouchers::operator(&db, &issue("gift")).await.unwrap();
    let redeem =
        |card: &Value, b: &Buyer| json!({"user_id":b.user,"owner_id":b.owner,"code":card["code"]});
    let call = |b: &Buyer, body: Value, unit: bool| {
        let mut req = Request::builder()
            .method("POST")
            .uri(format!("{BASE}/redeem"))
            .header("authorization", format!("Bearer {}", b.token))
            .header("content-type", "application/json");
        if unit {
            req = req.header("x-orange-ledger", "usd-micro-v1");
        }
        app.clone()
            .oneshot(req.body(Body::from(body.to_string())).unwrap())
    };
    assert_eq!(
        call(&buyer, redeem(&paid, &buyer), false)
            .await
            .unwrap()
            .status(),
        409
    );
    assert_eq!(
        call(&buyer, redeem(&paid, &buyer), true)
            .await
            .unwrap()
            .status(),
        422
    );
    let catalog = app
        .clone()
        .oneshot(
            Request::get(format!("{BASE}/catalog"))
                .header("authorization", format!("Bearer {}", buyer.token))
                .header("x-orange-ledger", "usd-micro-v1")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(catalog.status(), 200);
    assert_eq!(catalog.headers()["x-orange-ledger"], "usd-micro-v1");
    let data: Value =
        serde_json::from_slice(&to_bytes(catalog.into_body(), 4096).await.unwrap()).unwrap();
    assert_eq!(data["owner_id"], buyer.owner);
    assert_eq!(data["offers"], json!([]));
    for card in [&paid, &gift] {
        let id = card["voucher_id"].as_str().unwrap();
        let args = ["activate".into(), id.into(), id.into(), "590000".into()];
        assert!(cli(&["activate", id, id, "590000"]).status.success());
        vouchers::operator(&db, &args).await.unwrap();
        assert!(!cli(&["activate", id, id, "500000"]).status.success());
    }
    assert_eq!(
        call(&other, redeem(&paid, &buyer), true)
            .await
            .unwrap()
            .status(),
        403
    );
    let (first, retry) = tokio::join!(
        call(&buyer, redeem(&paid, &buyer), true),
        call(&buyer, redeem(&paid, &buyer), true)
    );
    for response in [first.unwrap(), retry.unwrap()] {
        assert_eq!(response.status(), 200);
        let receipt: Value =
            serde_json::from_slice(&to_bytes(response.into_body(), 1024).await.unwrap()).unwrap();
        assert_eq!(receipt["usd_micros"], "10000000");
        assert_eq!(receipt["voucher_id"], paid["voucher_id"]);
        assert!(receipt.get("code").is_none());
    }
    assert_eq!(
        call(&other, redeem(&paid, &other), true)
            .await
            .unwrap()
            .status(),
        422
    );
    assert_eq!(
        call(&buyer, redeem(&gift, &buyer), true)
            .await
            .unwrap()
            .status(),
        200
    );
    assert_eq!(buyer.credits(&db).await, 10_000_000);
    assert_eq!(other.credits(&db).await, 0);
    let balances:(i64,i64,i64,i64)=sqlx::query_as("SELECT gift,
        (SELECT count(*) FROM personal_voucher_redemptions),
        (SELECT sum(available)::bigint FROM test_purchase_lots),
        (SELECT count(*) FROM personal_wallet_activity WHERE owner_id=$1) FROM wallets WHERE owner_id=$1")
        .bind(&buyer.owner).fetch_one(db.pool()).await.unwrap();
    assert_eq!(balances, (10_000_000, 2, 10_000_000, 2));
    let sale = paid["voucher_id"].as_str().unwrap();
    let gift_id = gift["voucher_id"].as_str().unwrap();
    let request = uid();
    assert!(!cli(&["void", sale]).status.success());
    let unused = vouchers::operator(&db, &issue("gift")).await.unwrap();
    let unused_id = unused["voucher_id"].as_str().unwrap();
    assert!(
        cli(&["activate", unused_id, unused_id, "0"])
            .status
            .success()
    );
    assert!(cli(&["void", unused_id]).status.success());
    assert_eq!(
        call(&buyer, redeem(&unused, &buyer), true)
            .await
            .unwrap()
            .status(),
        422
    );
    assert!(!cli(&["hold", gift_id, &request, "100"]).status.success());
    assert!(!cli(&["hold", sale, &request, "1001"]).status.success());
    assert!(cli(&["hold", sale, &request, "300"]).status.success());
    assert!(cli(&["hold", sale, &request, "300"]).status.success());
    assert!(!cli(&["hold", sale, &request, "200"]).status.success());
    assert!(!cli(&["hold", sale, &uid(), "100"]).status.success());
    assert_eq!(buyer.credits(&db).await, 7_000_000);
    let checker = std::env::var("ORANGE_VOUCHER_CHECKER_URL").unwrap();
    let checker_cli = |args: &[&str]| {
        std::process::Command::new(env!("CARGO_BIN_EXE_orange-user-api"))
            .env("ORANGE_ENV", "development")
            .env("DATABASE_URL", &checker)
            .arg("--usd-sandbox")
            .args(args)
            .output()
            .expect("independent checker")
    };
    let fail = ["finish", sale, &request, "300", "failed", "ref_1"];
    assert!(!cli(&fail).status.success());
    assert!(checker_cli(&fail).status.success());
    assert!(checker_cli(&fail).status.success());
    assert_eq!(buyer.credits(&db).await, 10_000_000);
    let second = uid();
    assert!(cli(&["hold", sale, &second, "450"]).status.success());
    let success = ["finish", sale, &second, "450", "succeeded", "ref_2"];
    assert!(checker_cli(&success).status.success());
    assert!(checker_cli(&success).status.success());
    assert!(
        !checker_cli(&["finish", sale, &second, "450", "failed", "ref_2"])
            .status
            .success()
    );
    assert_eq!(buyer.credits(&db).await, 5_500_000);
    let summary: Value = serde_json::from_slice(&cli(&["inspect", sale]).stdout).unwrap();
    assert_eq!(summary["refundable_cents"], "550");
    let report: Value = serde_json::from_slice(&cli(&["report", "batch1"]).stdout).unwrap();
    assert_eq!(report["mismatches"], 0);
    assert_eq!(report["refunded"], "4500000");
    assert_eq!(report["channel_cost"], "1180000");
    assert_eq!(report["void"], 1);
    assert!(!report.to_string().contains(sale));
    let history = sqlx::query(include_str!("../src/auth/wallet_activity.sql"))
        .bind(&buyer.owner)
        .bind(&buyer.user)
        .bind(None::<String>)
        .bind(true)
        .fetch_all(db.pool())
        .await
        .unwrap();
    assert_eq!(history.len(), 4);
    use sqlx::Row;
    for row in history {
        assert!(matches!(
            row.get::<&str, _>("kind"),
            "refund_hold" | "refund_end"
        ));
        assert_eq!(row.get::<&str, _>("order_id"), sale);
        assert!(row.get::<Option<String>, _>("related_reference").is_some());
    }
    let mut tx = db.pool().begin().await.unwrap();
    sqlx::query(
        "UPDATE test_purchase_lots SET spent=spent+1,available=available-1 WHERE owner_id=$1",
    )
    .bind(&buyer.owner)
    .execute(&mut *tx)
    .await
    .unwrap();
    let drift: Value = sqlx::query_scalar(include_str!("../src/payments/vouchers/report.sql"))
        .bind("batch1")
        .fetch_one(&mut *tx)
        .await
        .unwrap();
    assert_eq!(drift["mismatches"], 1);
    tx.rollback().await.unwrap();
    println!(
        "USD_VOUCHERS void=1 independent_review=true failed_restored=true refunded=4500000 drift_detected=true"
    );
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(&buyer.grant)
        .execute(db.pool())
        .await
        .unwrap();
    assert_eq!(
        call(&buyer, redeem(&paid, &buyer), true)
            .await
            .unwrap()
            .status(),
        401
    );
    for (currency, units) in [("usd", 9000), ("eur", 5_000_000)] {
        let err = sqlx::query(
            "INSERT INTO test_credit_offers VALUES('acct_test','pack','price_test',$1,500,$2,true)",
        )
        .bind(currency)
        .bind(units)
        .execute(db.pool())
        .await
        .unwrap_err();
        assert_eq!(
            err.as_database_error().unwrap().code().as_deref(),
            Some("23514")
        );
    }
    sqlx::query("INSERT INTO test_credit_offers VALUES($1,'dev-pack','price_devUnits','usd',500,5000000,true)")
        .bind(merchant::MERCHANT).execute(db.pool()).await.unwrap();
    let (remote, addr, stop, server) = merchant::start().await;
    let sandbox = Sandbox::loopback_fixture(merchant::config(), addr).unwrap();
    for mode in [7, 21, 22, 23, 24, 25, 26] {
        remote.mode.store(mode, Ordering::SeqCst);
        assert!(matches!(
            sandbox.check_usd_offer(db.pool(), "dev-pack").await,
            Err(orange_control_plane::payments::Error::Mismatch)
        ));
    }
    remote.mode.store(0, Ordering::SeqCst);
    let check = sandbox
        .check_usd_offer(db.pool(), "dev-pack")
        .await
        .unwrap();
    assert_eq!(check["usd_micros"], "5000000");
    assert_eq!(check["webhook_verified"], false);
    assert_eq!(check["checkout_created"], false);
    assert_eq!(remote.posts.load(Ordering::SeqCst), 0);
    println!("USD_PREFLIGHT merchant=loopback invalid_rejected=7 session_posts=0");
    let merchant_api = Payments::new(identity, sandbox);
    let with_ledger = |market| {
        merchant_api
            .router()
            .layer(axum::middleware::from_fn(move |req, next| {
                vouchers::check_unit(Some(market), req, next)
            }))
    };
    let combined = with_ledger(vouchers::Market::Official);
    let id = uid();
    let usd_intent = |action: &str| {
        let mut v = other.intent(&id, action);
        v["offer"]["microcredits"] = json!("5000000");
        v
    };
    other
        .request(&combined, "orders", usd_intent("create"), 201, true)
        .await;
    // Changing or deactivating a Price after the operator check must stop
    // the request before the only permitted Checkout POST.
    let open = format!("orders/{id}/session");
    for mode in [24, 25] {
        remote.mode.store(mode, Ordering::SeqCst);
        other
            .request(&combined, &open, usd_intent("open"), 409, true)
            .await;
        assert_eq!(remote.posts.load(Ordering::SeqCst), 0);
        assert_eq!(other.credits(&db).await, 0);
    }
    remote.mode.store(0, Ordering::SeqCst);
    other
        .request(
            &combined,
            &format!("orders/{id}/session"),
            usd_intent("open"),
            200,
            true,
        )
        .await;
    let original = other.credits(&db).await;
    for market in [vouchers::Market::Official, vouchers::Market::Independent] {
        let router = with_ledger(market);
        for path in [
            "return",
            "return?status=paid&order=forged",
            "return?cancel=true",
        ] {
            let reply = router
                .clone()
                .oneshot(
                    Request::get(format!("{BASE}/{path}"))
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(reply.status(), 200);
            assert_eq!(reply.headers()["cache-control"], "private, no-store");
            assert_eq!(reply.headers()["referrer-policy"], "no-referrer");
            assert_eq!(reply.headers()["x-orange-ledger"], market.ledger_header());
            let body = to_bytes(reply.into_body(), 1024).await.unwrap();
            assert_eq!(
                body.as_ref(),
                "请返回 Orange Agent 桌面端查询原测试订单。此页面不代表支付成功。".as_bytes()
            );
        }
        for req in [
            Request::post(format!("{BASE}/return")),
            Request::get(format!("{BASE}/return/")),
            Request::get(format!("{BASE}/return")).header("x-orange-ledger", "wrong"),
            Request::get(format!("{BASE}/return"))
                .header("x-orange-ledger", market.ledger_header())
                .header("x-orange-ledger", market.ledger_header()),
            Request::get(format!("{BASE}/orders/{id}")),
            Request::get(format!("{BASE}/catalog")),
            Request::post(format!("{BASE}/orders/{id}/reconcile")),
        ] {
            let res = router
                .clone()
                .oneshot(req.body(Body::empty()).unwrap())
                .await
                .unwrap();
            assert_eq!(res.status(), 409);
            assert_eq!(
                serde_json::from_slice::<Value>(&to_bytes(res.into_body(), 1024).await.unwrap())
                    .unwrap()["code"],
                "LEDGER_UNIT_MISMATCH"
            );
        }
    }
    assert_eq!(other.credits(&db).await, original);
    assert_eq!(
        other
            .request(&combined, &format!("orders/{id}"), Value::Null, 200, true)
            .await["state"],
        "open"
    );
    println!("USD_RETURN official=true independent=true forged_credit=0 guarded_routes=true");
    assert_eq!(remote.fixed_usd_posts.load(Ordering::SeqCst), 1);
    // All ordinary USD fields remain correct. A different customer-facing
    // amount or currency still disqualifies the entire receipt.
    for mode in [31, 32, 33, 34, 35] {
        remote.mode.store(mode, Ordering::SeqCst);
        other
            .request(
                &combined,
                &format!("orders/{id}/reconcile"),
                usd_intent("reconcile"),
                409,
                true,
            )
            .await;
        assert_eq!(other.credits(&db).await, original);
        let held = other
            .request(&combined, &open, usd_intent("open"), 200, true)
            .await;
        assert_eq!(held["state"], "review_required");
        assert!(held["checkout_url"].is_null());
        assert_eq!(remote.posts.load(Ordering::SeqCst), 1);
    }
    remote.mode.store(0, Ordering::SeqCst);
    for _ in 0..2 {
        other
            .request(
                &combined,
                &format!("orders/{id}/reconcile"),
                usd_intent("reconcile"),
                200,
                true,
            )
            .await;
    }
    assert_eq!(remote.posts.load(Ordering::SeqCst), 1);
    assert_eq!(other.credits(&db).await, 5_000_000);
    assert_eq!(buyer.credits(&db).await, 5_500_000);
    println!("USD_CHECKOUT merchant=loopback posts=1 replay=verified credited=5000000");
    // A contradictory creation response is ambiguous: no URL, no redispatch.
    let second = uid();
    let second_intent = |action| {
        let mut v = usd_intent(action);
        v["order_id"] = json!(second);
        v
    };
    remote.mode.store(30, Ordering::SeqCst);
    other
        .request(&combined, "orders", second_intent("create"), 201, true)
        .await;
    let second_open = format!("orders/{second}/session");
    other
        .request(&combined, &second_open, second_intent("open"), 409, true)
        .await;
    let unknown = other
        .request(&combined, &second_open, second_intent("open"), 200, true)
        .await;
    assert_eq!(unknown["state"], "unknown");
    assert!(unknown["checkout_url"].is_null());
    assert_eq!(other.credits(&db).await, 5_000_000);
    assert_eq!(remote.posts.load(Ordering::SeqCst), 2);
    assert_eq!(remote.fixed_usd_posts.load(Ordering::SeqCst), 2);
    println!(
        "USD_PRESENTMENT blocked_before_send=2 rejected_receipts=5 invalid_creation=unknown replay_posts=0"
    );
    // A signed notification only initiates retrieval. An inconsistent
    // presentment still prevents credit even when the event says "paid".
    let clock: i64 =
        sqlx::query_scalar("SELECT floor(extract(epoch FROM clock_timestamp()))::bigint")
            .fetch_one(db.pool())
            .await
            .unwrap();
    let mut notice = json!({"id":"evt_wrong_presentment","object":"event","livemode":false,
        "type":"checkout.session.completed","data":{"object":{"id":format!("cs_test_{}",second.replace('-', "")),
        "object":"checkout.session","metadata":{"orange_order_id":second},"payment_status":"paid"}}});
    use payment_webhook::webhook;
    for (event, mode, expected, credits) in [
        ("evt_wrong_presentment", 32, "review_required", 5_000_000),
        ("evt_consistent_receipt", 0, "credited", 10_000_000),
        ("evt_late_currency_change", 33, "credited", 10_000_000),
    ] {
        notice["id"] = json!(event);
        remote.mode.store(mode, Ordering::SeqCst);
        let before = other.credits(&db).await;
        for _ in 0..2 {
            assert_eq!(
                webhook(&combined, &notice, merchant::SIGNING, clock, false).await,
                204
            );
        }
        assert_eq!(other.credits(&db).await, before);
        assert!(merchant_api.process_one().await.unwrap());
        assert!(!merchant_api.process_one().await.unwrap());
        let order = other
            .request(
                &combined,
                &format!("orders/{second}"),
                Value::Null,
                200,
                true,
            )
            .await;
        assert_eq!(order["state"], expected);
        assert!(order["checkout_url"].is_null());
        assert_eq!(other.credits(&db).await, credits);
    }
    assert_eq!(remote.posts.load(Ordering::SeqCst), 2);
    println!(
        "USD_WEBHOOK deliveries=6 processed=3 wrong_currency_credits=0 recovered=5000000 late_delta=0"
    );
    stop.send(()).unwrap();
    server.await.unwrap();
}
