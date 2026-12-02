use super::*;
use orange_protocol::pricing::{CreateConstrainedTextQuote, TextPlacement};

async fn http(
    c: &Case,
    method: &str,
    path: &str,
    key: Option<&str>,
    body: serde_json::Value,
) -> (u16, serde_json::Value) {
    let app =
        orange_control_plane::artifacts::http::router(c.f.identity.clone(), c.f.objects.clone());
    let mut req = axum::http::Request::builder()
        .method(method)
        .uri(path)
        .body(axum::body::Body::from(
            serde_json::to_vec(&body).expect("fixture JSON"),
        ))
        .expect("request");
    *req.headers_mut() = c.f.headers.clone();
    if let Some(key) = key {
        req.headers_mut()
            .insert("idempotency-key", key.parse().expect("key"));
    }
    req.headers_mut()
        .insert("content-type", "application/json".parse().expect("JSON"));
    let r = app.oneshot(req).await.expect("real user router");
    let code = r.status().as_u16();
    assert_eq!(r.headers()["cache-control"], "no-store");
    (
        code,
        serde_json::from_slice(
            &axum::body::to_bytes(r.into_body(), 65536)
                .await
                .expect("bounded HTTP"),
        )
        .expect("parse"),
    )
}
async fn catalog(c: &Case, region: &str, model: &str, limit: i64) -> Vec<serde_json::Value> {
    let path = format!(
        "/api/v1/text-capacity?region_id={region}&model_version={model}&estimated_input_units=11&output_limit=32&max_amount={limit}"
    );
    let (status, v) = http(c, "GET", &path, None, serde_json::Value::Null).await;
    assert_eq!(status, 200, "{v}");
    v["candidates"]
        .as_array()
        .expect("bounded candidates")
        .clone()
}
async fn request(c: &Case, terms: &CreateConstrainedTextQuote) -> (u16, serde_json::Value) {
    http(
        c,
        "POST",
        &format!("/api/v1/owners/{}/constrained-text-quotes", c.f.owner),
        Some(&terms.request.request_id),
        serde_json::to_value(terms).expect("constrained intent"),
    )
    .await
}
async fn region(d: &Device, value: &str) -> Result<(), sqlx::Error> {
    sqlx::query("UPDATE nodes SET region_id=$2 WHERE node_id=$1")
        .bind(&d.node)
        .bind(value)
        .execute(d.store.pool())
        .await
        .map(|_| ())
}
fn terms(c: &Case) -> CreateConstrainedTextQuote {
    CreateConstrainedTextQuote {
        request: quote_request(c, 32),
        placement: TextPlacement {
            region_id: "jp".into(),
            model_version: c.f.request.model_version.clone(),
            max_amount: "990".to_owned().try_into().expect("cap"),
        },
    }
}
async fn facts(c: &Case) -> (i64, i64, i64, i64, i64) {
    sqlx::query_as("SELECT w.gift,w.reserved_gift,b.reserved,
       (SELECT count(*) FROM jobs WHERE owner_id=w.owner_id),
       (SELECT count(*) FROM ledger_transactions WHERE owner_id=w.owner_id)
       FROM wallets w JOIN budget_roots b USING(owner_id) WHERE w.owner_id=$1 AND b.root_budget_id=$2")
        .bind(&c.f.owner).bind(&c.budget).fetch_one(c.f.d.store.pool()).await.expect("independent wallet and job totals")
}
async fn quote_count(c: &Case) -> i64 {
    sqlx::query_scalar("SELECT count(*) FROM quote_metering WHERE owner_id=$1")
        .bind(&c.f.owner)
        .fetch_one(c.f.d.store.pool())
        .await
        .expect("issued metered quotes")
}
#[tokio::test]
async fn price_and_registered_region_filter_before_cost_sort_without_holds() {
    let c = setup_priced("client-aa").await;
    region(&c.f.d, "jp").await.expect("register JP node");
    let n = device("client-ab").await;
    region(&n, "us").await.expect("register US node");
    sqlx::query("INSERT INTO wallets(owner_id) VALUES($1)")
        .bind(&n.owner)
        .execute(n.store.pool())
        .await
        .expect("supplier wallet");
    let cheap = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        SELECT $1,$2,execution_profile_id,meter_profile_digest,1,1,output_limit,fee_bps FROM text_prices WHERE price_version=$3")
        .bind(&cheap).bind(&n.node).bind(&c.price).execute(n.store.pool()).await.expect("reviewed cheaper offer fixture");
    let model = &c.f.request.model_version;
    let before = facts(&c).await;
    assert!(catalog(&c, "jp", model, 990).await.is_empty());
    let gateway = Running::start_with_output(&n.store, c.f.objects.clone()).await;
    let (a, _, _) = idle(&c, &gateway).await;
    let (b, _, _) = idle_for_device(&n, &gateway).await;
    let japan = catalog(&c, "jp", model, 990).await;
    assert_eq!(japan.len(), 1);
    assert_eq!(japan[0]["price"]["price_version"], c.price);
    assert_eq!(japan[0]["estimated_max_amount"], "214");
    assert!(catalog(&c, "jp", model, 213).await.is_empty());
    assert!(catalog(&c, "cn", model, 990).await.is_empty());
    assert!(
        catalog(&c, "jp", "different-approved-version", 990)
            .await
            .is_empty()
    );
    assert_eq!(
        catalog(&c, "us", model, 2).await[0]["price"]["price_version"],
        cheap
    );
    region(&n, "jp")
        .await
        .expect("move fixture before accepting any job");
    let both = catalog(&c, "jp", model, 990).await;
    assert_eq!(both.len(), 2);
    assert_eq!(both[0]["price"]["node_id"], n.node);
    assert_eq!(both[1]["price"]["node_id"], c.f.d.node);
    sqlx::query("UPDATE text_prices SET enabled=false WHERE price_version=$1")
        .bind(&cheap)
        .execute(n.store.pool())
        .await
        .expect("retire cheap price");
    let tie = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        SELECT $1,$2,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps FROM text_prices WHERE price_version=$3")
        .bind(&tie).bind(&n.node).bind(&c.price).execute(n.store.pool()).await.expect("equal-rate fixture");
    let equal = catalog(&c, "jp", model, 990).await;
    let mut ids = vec![n.node.clone(), c.f.d.node.clone()];
    ids.sort();
    assert_eq!(
        equal
            .iter()
            .map(|row| row["price"]["node_id"].as_str().expect("node"))
            .collect::<Vec<_>>(),
        ids
    );
    sqlx::query("UPDATE nodes SET state='quarantined' WHERE node_id=$1")
        .bind(&n.node)
        .execute(n.store.pool())
        .await
        .expect("quarantine");
    assert_eq!(catalog(&c, "jp", model, 990).await.len(), 1);
    let q = "/api/v1/text-capacity?region_id=elsewhere&model_version=model&estimated_input_units=1&output_limit=32&max_amount=100";
    assert_eq!(
        http(&c, "GET", q, None, serde_json::Value::Null).await.0,
        422
    );
    assert_eq!(facts(&c).await, before);
    assert_eq!(quote_count(&c).await, 0);
    a.close();
    b.close();
    gateway.stop().await;
    c.meter.shutdown().await.expect("meter stopped");
    c.f.objects.drain().await.expect("objects drained");
}

#[tokio::test]
async fn immutable_quote_rejects_a_relocated_node_and_preserves_original_funds_and_receipt() {
    let mut c = setup_priced("client-ac").await;
    region(&c.f.d, "jp").await.expect("JP");
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (connection, _, _) = idle(&c, &gateway).await;
    let mut r = terms(&c);
    let before = facts(&c).await;
    r.placement.region_id = "hk".into();
    assert_ne!(request(&c, &r).await.0, 201);
    r.placement.region_id = "jp".into();
    r.placement.model_version = "other".into();
    assert_ne!(request(&c, &r).await.0, 201);
    r.placement.model_version = c.f.request.model_version.clone();
    r.placement.max_amount = "1".to_owned().try_into().expect("ceiling");
    let (denied, reason) = request(&c, &r).await;
    assert_eq!(denied, 409);
    assert_eq!(reason["code"], "PLACEMENT_CEILING_EXCEEDED");
    assert_eq!(quote_count(&c).await, 0);
    assert_eq!(facts(&c).await, before);
    r.placement.max_amount = "990".to_owned().try_into().expect("original amount");
    let (code, receipt) = request(&c, &r).await;
    assert_eq!(code, 201, "{receipt}");
    assert_eq!(receipt["placement"]["region_id"], "jp");
    let q: TextQuoteView = serde_json::from_value(receipt["quote"].clone()).expect("true quote");
    assert!(q.max_amount.0.units() <= 990);
    assert_eq!(request(&c, &r).await, (201, receipt.clone()));
    let mut changed = r.clone();
    changed.placement.max_amount = "991".to_owned().try_into().expect("different cap");
    assert_eq!(request(&c, &changed).await.0, 409);
    assert_eq!(
        http(
            &c,
            "POST",
            &format!("/api/v1/owners/{}/text-quotes", c.f.owner),
            Some(&r.request.request_id),
            serde_json::to_value(&r.request).expect("ordinary quote")
        )
        .await
        .0,
        409
    );
    region(&c.f.d, "us")
        .await
        .expect("quote does not reserve capacity");
    assert_eq!(request(&c, &r).await, (201, receipt));
    let body = serde_json::json!({"quote_id":q.quote_id,"purpose":"primary","root_budget_id":q.root_budget_id,
                               "invocation_id":q.invocation_id,"request_projection_digest":q.request_projection_digest});
    let (status, error) = http(
        &c,
        "POST",
        &format!("/api/v1/owners/{}/jobs", c.f.owner),
        Some("stale-placement"),
        body,
    )
    .await;
    assert_eq!(status, 409, "{error}");
    assert_eq!(error["code"], "QUOTED_PLACEMENT_CHANGED");
    assert_eq!(facts(&c).await, before);
    region(&c.f.d, "jp")
        .await
        .expect("original registered location restored");
    submit_mode(&mut c, &q, false).await;
    assert!(
        catalog(&c, "jp", &c.f.request.model_version, 990)
            .await
            .is_empty(),
        "queued work occupies the quoted node"
    );
    let receipt_path = format!("/api/v1/owners/{}/jobs/{}/placement", c.f.owner, c.f.job);
    let original = serde_json::json!({"kind":"bound","job_id":c.f.job,"quote_id":q.quote_id,"price_version":q.price_version,
        "placement":r.placement,"quoted_max_amount":q.max_amount});
    assert_eq!(
        http(&c, "GET", &receipt_path, None, serde_json::Value::Null).await,
        (200, original.clone())
    );
    let forbidden = region(&c.f.d, "us")
        .await
        .expect_err("active job pins original region");
    assert_eq!(
        forbidden.as_database_error().and_then(|e| e.constraint()),
        Some("live_text_location_fk")
    );
    c.f.d
        .store
        .cancel_queued(&c.f.owner, &c.f.job, "cancel-constrained")
        .await
        .expect("release original hold");
    region(&c.f.d, "us")
        .await
        .expect("known unstarted cancellation releases the pin");
    // Independent login session has no original quote in client storage. The node moved since cancellation.
    let token = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    let session_id = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        SELECT $1,$2,$3,$4,t,t+3600,t+3600 FROM (SELECT extract(epoch FROM now())::bigint t) clock")
        .bind(hash_secret(&token)).bind(&session_id).bind(&c.f.user).bind(Uuid::new_v4().to_string())
        .execute(c.f.d.store.pool()).await.expect("second real session fixture");
    c.f.headers.insert(
        "cookie",
        format!("{USER_COOKIE}={token}")
            .parse()
            .expect("session cookie"),
    );
    assert_eq!(
        http(&c, "GET", &receipt_path, None, serde_json::Value::Null).await,
        (200, original)
    );
    sqlx::query("UPDATE user_sessions SET revoked=true WHERE session_id=$1")
        .bind(&session_id)
        .execute(c.f.d.store.pool())
        .await
        .expect("withdraw second session");
    assert_eq!(
        http(&c, "GET", &receipt_path, None, serde_json::Value::Null)
            .await
            .0,
        401
    );
    println!(
        "placement_receipt: same_original_after_retag_and_second_login=true revoked_session_denied=true"
    );
    let after = facts(&c).await;
    assert_eq!((after.0, after.1, after.2), (before.0, before.1, before.2));
    assert_eq!(after.3, before.3 + 1);
    connection.close();
    gateway.stop().await;
    c.meter.shutdown().await.expect("meter stopped");
    c.f.objects.drain().await.expect("objects drained");
}

#[tokio::test]
async fn stale_region_snapshot_cannot_relocate_a_job_and_lost_worker_keeps_its_location_pin() {
    let mut c = setup_priced("client-ad").await;
    region(&c.f.d, "jp").await.expect("record region");
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (mut connection, mut node, mut journal) = idle(&c, &gateway).await;
    let r = terms(&c);
    let (status, receipt) = request(&c, &r).await;
    assert_eq!(status, 201, "{receipt}");
    let q: TextQuoteView =
        serde_json::from_value(receipt["quote"].clone()).expect("regional quote");
    let pool = c.f.d.store.pool().clone();
    let mut stale = pool.begin().await.expect("old operator transaction");
    sqlx::query("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")
        .execute(&mut *stale)
        .await
        .expect("stable snapshot");
    assert_eq!(
        sqlx::query_scalar::<_, i64>(
            "SELECT count(*) FROM live_text_job_locations WHERE node_id=$1"
        )
        .bind(&c.f.d.node)
        .fetch_one(&mut *stale)
        .await
        .expect("no live job yet"),
        0
    );
    submit(&mut c, &q).await;
    let blocked = sqlx::query("UPDATE nodes SET region_id='hk' WHERE node_id=$1")
        .bind(&c.f.d.node)
        .execute(&mut *stale)
        .await
        .expect_err("old snapshot cannot violate location");
    assert!(matches!(
        blocked
            .as_database_error()
            .and_then(|e| e.code())
            .as_deref(),
        Some("40001" | "23503")
    ));
    stale.rollback().await.expect("operator rollback");
    let header = execute_header(&c, &mut connection, &mut node, &mut journal, &candidate()).await;
    assert_eq!(
        header
            .accepted
            .expect("confirmed assignment")
            .lease
            .expect("lease")
            .job_id,
        c.f.job
    );
    let job =
        c.f.d
            .store
            .job(&c.f.owner, &c.f.job)
            .await
            .expect("granted job");
    assert_eq!(job.execution_state, "running");
    assert!(job.charge.is_none());
    connection.close();
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let state: String =
                sqlx::query_scalar("SELECT state FROM worker_execution_attempts WHERE job_id=$1")
                    .bind(&c.f.job)
                    .fetch_one(&pool)
                    .await
                    .expect("attempt state");
            if state == "unknown" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("lost mTLS session was fenced");
    assert_eq!(
        region(&c.f.d, "cn")
            .await
            .expect_err("unknown attempt pins location")
            .as_database_error()
            .and_then(|e| e.constraint()),
        Some("live_text_location_fk")
    );
    assert!(
        sqlx::query("DELETE FROM live_text_job_locations WHERE job_id=$1")
            .bind(&c.f.job)
            .execute(&pool)
            .await
            .is_err()
    );
    let held = facts(&c).await;
    assert_eq!(held.1, q.max_amount.0.units());
    assert_eq!(held.2, q.max_amount.0.units());
    gateway.stop().await;
    c.meter.shutdown().await.expect("meter stopped");
    c.f.objects.drain().await.expect("objects drained");
}

#[tokio::test]
async fn actual_small_cpu_job_verifies_its_registered_location_charge_and_confirmed_release() {
    let c = setup_priced("client-ae").await;
    region(&c.f.d, "jp").await.expect("record test node region");
    let placement = terms(&c).placement;
    run_native_priced_case(c, false, Some(placement)).await;
}
