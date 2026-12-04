//! Real personal sessions, PostgreSQL, fixed CPU meter and worker polling.
use super::*;
use axum::{
    Router,
    body::{Body, to_bytes},
    http::{HeaderMap, Request},
};
use serde_json::{Value, json};

async fn call(
    app: &Router,
    headers: &HeaderMap,
    method: &str,
    path: &str,
    body: Option<Value>,
    key: &str,
) -> (u16, Value) {
    let mut req = Request::builder()
        .method(method)
        .uri(path)
        .body(Body::from(body.map(|v| v.to_string()).unwrap_or_default()))
        .expect("request");
    *req.headers_mut() = headers.clone();
    req.headers_mut()
        .insert("content-type", "application/json".parse().expect("media"));
    req.headers_mut()
        .insert("idempotency-key", key.parse().expect("key"));
    let response = app.clone().oneshot(req).await.expect("actual router");
    let status = response.status().as_u16();
    let bytes = to_bytes(response.into_body(), 1 << 20).await.expect("body");
    (
        status,
        serde_json::from_slice(&bytes).expect("JSON response"),
    )
}

fn change(revision: u64, input: u64, output: u64) -> Value {
    json!({"expected_revision":revision.to_string(),"minimum":{"modality":"text","input_per_1000":input.to_string(),"output_per_1000":output.to_string()}})
}

#[tokio::test]
async fn owner_floor_fences_unstarted_jobs_preserves_original_quotes_and_never_reprices_running_work()
 {
    let mut c = setup_priced("client-ed").await;
    let server = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (mut connection, mut node, mut journal) = idle(&c, &server).await;
    let q = quote_http(&c, &quote_request(&c, 32)).await;
    let app =
        orange_control_plane::artifacts::http::router(c.f.identity.clone(), c.f.objects.clone());
    let db = c.f.d.store.pool().clone();
    let token = random_secret();
    let csrf = random_secret();
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
      SELECT $1,$2,$3,$4,t,t+1800,t+3600 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
        .bind(hash_secret(&token)).bind(Uuid::new_v4().to_string()).bind(&c.f.d.user).bind(&csrf).execute(&db).await.expect("scoped supplier session fixture");
    let mut supplier = c.f.headers.clone();
    supplier.insert(
        "cookie",
        format!("{USER_COOKIE}={token}")
            .parse()
            .expect("private session"),
    );
    supplier.insert("x-csrf-token", csrf.parse().expect("csrf"));
    let list = format!("/api/v1/owners/{}/worker-offers/text", c.f.d.owner);
    let path = format!("{list}/{}/minimum-net-rates", c.price);
    let (status, start) = call(&app, &supplier, "GET", &list, None, "read").await;
    assert_eq!(status, 200, "{start}");
    assert_eq!(start["items"][0]["revision"], "0");
    assert_eq!(start["items"][0]["minimum"]["input_per_1000"], "0");
    let (foreign, _) = call(
        &app,
        &c.f.headers,
        "PUT",
        &path,
        Some(change(0, 1, 2)),
        "foreign",
    )
    .await;
    assert!(matches!(foreign, 403 | 404));
    assert_eq!(
        call(
            &app,
            &supplier,
            "PUT",
            &path,
            Some(change(0, 1600, 4800)),
            "exact"
        )
        .await
        .1["meets_minimum"],
        true
    );
    let raised = call(
        &app,
        &supplier,
        "PUT",
        &path,
        Some(change(1, 1601, 4800)),
        "raise",
    )
    .await;
    assert_eq!(raised.0, 200, "{:?}", raised.1);
    assert_eq!(raised.1["meets_minimum"], false);
    assert_eq!(
        call(
            &app,
            &supplier,
            "PUT",
            &path,
            Some(change(1, 1601, 4800)),
            "raise"
        )
        .await,
        raised
    );
    assert_eq!(
        call(
            &app,
            &supplier,
            "PUT",
            &path,
            Some(change(1, 900, 4800)),
            "raise"
        )
        .await
        .0,
        409
    );
    assert_eq!(
        call(
            &app,
            &supplier,
            "PUT",
            &path,
            Some(change(1, 900, 4800)),
            "stale"
        )
        .await
        .0,
        409
    );
    let prices = call(
        &app,
        &c.f.headers,
        "GET",
        "/api/v1/text-prices",
        None,
        "list",
    )
    .await;
    assert_eq!(prices.0, 200);
    assert!(
        !prices
            .1
            .as_array()
            .expect("price list")
            .iter()
            .any(|v| v["price_version"] == c.price)
    );
    let submit_path = format!("/api/v1/owners/{}/jobs", c.f.owner);
    let terms = json!({"root_budget_id":q.root_budget_id,"invocation_id":q.invocation_id,"purpose":"primary","quote_id":q.quote_id,"request_projection_digest":q.request_projection_digest});
    let old_balance:(i64,i64)=sqlx::query_as("SELECT w.reserved_gift+w.reserved_earned+w.reserved_purchased,b.reserved FROM wallets w JOIN budget_roots b USING(owner_id) WHERE w.owner_id=$1 AND b.root_budget_id=$2").bind(&c.f.owner).bind(&q.root_budget_id).fetch_one(&db).await.expect("original funds");
    let denied = call(
        &app,
        &c.f.headers,
        "POST",
        &submit_path,
        Some(terms),
        "denied-minimum",
    )
    .await;
    assert_eq!(denied.0, 409, "{:?}", denied.1);
    assert_eq!(denied.1["code"], "PROVIDER_MINIMUM_RATE");
    let balance:(i64,i64)=sqlx::query_as("SELECT w.reserved_gift+w.reserved_earned+w.reserved_purchased,b.reserved FROM wallets w JOIN budget_roots b USING(owner_id) WHERE w.owner_id=$1 AND b.root_budget_id=$2").bind(&c.f.owner).bind(&q.root_budget_id).fetch_one(&db).await.expect("unchanged funds");
    assert_eq!(balance, old_balance);
    assert_eq!(
        sqlx::query_scalar::<_, i64>("SELECT count(*) FROM jobs WHERE quote_id=$1")
            .bind(&q.quote_id)
            .fetch_one(&db)
            .await
            .expect("no denied job"),
        0
    );
    let restore = call(
        &app,
        &supplier,
        "PUT",
        &path,
        Some(change(2, 1600, 4800)),
        "restore",
    )
    .await;
    assert_eq!(restore.1["revision"], "3");
    assert_eq!(restore.1["meets_minimum"], true);
    submit(&mut c, &q).await;
    let next = call(
        &app,
        &supplier,
        "PUT",
        &path,
        Some(change(3, 1600, 4801)),
        "hold",
    )
    .await;
    assert_eq!(next.1["meets_minimum"], false);
    assert!(
        connection
            .poll_execution("priced-test", &mut node, &mut journal)
            .await
            .expect("provider heartbeat")
            .assignment
            .is_none()
    );
    let active = call(
        &app,
        &supplier,
        "PUT",
        &path,
        Some(change(4, 0, 0)),
        "resume",
    )
    .await;
    assert_eq!(active.1["revision"], "5");
    let header = execute_header(&c, &mut connection, &mut node, &mut journal, &candidate()).await;
    assert_eq!(
        header
            .accepted
            .as_ref()
            .and_then(|a| a.lease.as_ref())
            .expect("actual started lease")
            .job_id,
        c.f.job
    );
    let max = call(
        &app,
        &supplier,
        "PUT",
        &path,
        Some(change(5, i64::MAX as u64, i64::MAX as u64)),
        "after-start",
    )
    .await;
    assert_eq!(max.1["meets_minimum"], false);
    let (state,amount,price):(String,i64,String)=sqlx::query_as("SELECT j.execution_state,q.max_amount,q.price_version FROM jobs j JOIN quotes q USING(quote_id) WHERE j.job_id=$1").bind(&c.f.job).fetch_one(&db).await.expect("original started job");
    assert_eq!(state, "running");
    assert_eq!(price, c.price);
    assert_eq!(amount, q.max_amount.0.units());
    println!(
        "PASS supplier rate floors: exact equality, stale edits, two independently compared units, unstarted dispatch suppression, unchanged original started terms"
    );
}
