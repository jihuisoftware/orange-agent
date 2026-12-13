//! Provider interrupt, current CPU Worker, cleanup/settlement and late delivery.
//! Identity and pending OIDC approval are fixtures in the disposable database.
use super::super::host_cases as host;
use super::*;
use axum::{
    Router,
    body::{Body, to_bytes},
    http::Request,
};
use orange_control_plane::auth::{hash_secret, random_secret};
use serde_json::{Value, json};

async fn call(
    app: &Router,
    key: &str,
    method: &str,
    path: &str,
    body: Value,
    id: &str,
) -> (u16, Value) {
    let mut req = Request::builder()
        .method(method)
        .uri(path)
        .header("Authorization", format!("Bearer {key}"));
    if !id.is_empty() {
        req = req.header("Idempotency-Key", id);
    }
    let request = if body.is_null() {
        req.body(Body::empty())
    } else {
        req.header("content-type", "application/json")
            .body(Body::from(body.to_string()))
    }
    .expect("build request");
    let res = app
        .clone()
        .oneshot(request)
        .await
        .expect("route interrupt request");
    let status = res.status().as_u16();
    let bytes = to_bytes(res.into_body(), 65536)
        .await
        .expect("read bounded result");
    (
        status,
        if bytes.is_empty() {
            Value::Null
        } else {
            serde_json::from_slice(&bytes).expect("decode response")
        },
    )
}
const PAIR: &str = "/api/v1/automation/supply-interrupt-pairing";
const PATH: &str = "/api/v1/automation/supply";

const MANAGE: &str = "/api/v1/automation/supply-control-pairing";
async fn authorize(c: &Case, app: &Router, manage: bool) -> String {
    let (prefix, route, scope) = if manage {
        ("oc1", MANAGE, "supply:manage")
    } else {
        ("oi1", PAIR, "supply:interrupt")
    };
    let pool = c.f.d.store.pool();
    let id = Uuid::new_v4().to_string();
    let grant = Uuid::new_v4().to_string();
    let proof = Uuid::new_v4().simple().to_string();
    let key = format!("{prefix}.{grant}.{}", hash_secret(&random_secret()));
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        VALUES($1,$2,$3,$4,0,floor(extract(epoch FROM clock_timestamp()))::bigint+300,
            floor(extract(epoch FROM clock_timestamp()))::bigint+300)")
        .bind(hash_secret(&random_secret())).bind(&id).bind(&c.f.d.user).bind(random_secret()).execute(pool).await.expect("create session");
    sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,proof_hash,expires_unix,desktop_scope)
        VALUES($1::text::uuid,$2,$3,$4,$5,$6,floor(extract(epoch FROM clock_timestamp()))::bigint+180,$7)")
        .bind(grant).bind(id).bind(&c.f.d.user).bind(&c.f.d.owner).bind(hash_secret(&key)).bind(hash_secret(&proof)).bind(scope)
        .execute(pool).await.expect("create grant");
    let (code, approval) = call(
        app,
        &key,
        "POST",
        route,
        json!({"scope":scope,"proof":proof}),
        "",
    )
    .await;
    assert_eq!(code, 200);
    assert_eq!(approval["scope"], scope);
    key
}

async fn current(app: &Router, key: &str) -> Value {
    let (code, result) = call(app, key, "GET", PATH, Value::Null, "").await;
    assert_eq!(code, 200);
    assert_eq!(result["scope"], "supply:interrupt");
    assert_eq!(
        result["data"].as_array().expect("read device list").len(),
        1
    );
    let device = result["data"][0].clone();
    for field in [
        "job_id",
        "attempt_id",
        "lease_id",
        "session_id",
        "command_id",
        "fencing_token",
    ] {
        assert!(device.get(field).is_none());
    }
    assert_eq!(device["can_resume"], false);
    device
}

async fn exercise(delivery_wins: bool, certificate: &str) {
    let mut c = setup_priced(certificate).await;
    assert_ne!(c.f.d.owner, c.f.owner);
    let app = orange_control_plane::auth::routes::router(c.f.identity.clone());
    let manage = authorize(&c, &app, true).await;
    let key = authorize(&c, &app, false).await;
    let other = authorize(&c, &app, false).await;
    c.f.request.messages = vec![orange_protocol::model::Message::plain(
        orange_protocol::model::Role::User,
        "Count from 1 to 10000, one number per line. Continue until every number has been written."
            .into(),
    )];
    c.f.request.max_output_tokens = 1024;
    replace_input(&mut c).await;
    let server = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let root = runtime();
    let path = host::configuration_port(&c.f, server.port, &profile(), root.path());
    host::enable_outputs(&path);
    let mut config: Value =
        serde_json::from_slice(&std::fs::read(&path).expect("read fixture config"))
            .expect("parse fixture config");
    config["confirm_cleanup"] = json!(true);
    std::fs::write(
        &path,
        serde_json::to_vec(&config).expect("serialize updated config"),
    )
    .expect("write updated config");
    let (mut worker, mut events) = host::start(&path);
    host::event(&mut events, "ready").await;
    let initial = current(&app, &key).await;
    assert!(initial.get("interrupt_token").is_none());
    let q = quote_http(&c, &quote_request(&c, 64)).await;
    submit(&mut c, &q).await;
    host::ready_model(root.path()).await;
    let status = current(&app, &key).await;
    let token = status["interrupt_token"]
        .as_str()
        .expect("only a running, current CPU attempt");
    assert!(orange_protocol::valid_digest(token));
    assert_eq!(status["occupancy"], "running");
    let input = json!({"action":"interrupt","node_version":status["node_version"],
                     "expected_revision":status["revision"],"interrupt_token":token});
    let path_api = format!("{PATH}/{}", c.f.d.node);
    let intent = Uuid::new_v4().to_string();
    let send = |key, body| call(&app, key, "PUT", &path_api, body, &intent);
    assert_eq!(send(&manage, input.clone()).await.0, 403);
    assert_eq!(send(&other, input.clone()).await.0, 409);
    let mut wrong = input.clone();
    wrong["interrupt_token"] = json!("0".repeat(64));
    assert_eq!(send(&key, wrong.clone()).await.0, 409);
    assert_eq!(current(&app, &key).await, status);
    let pool = c.f.d.store.pool();
    if delivery_wins {
        host::event(&mut events, "response_committed").await;
        host::event(&mut events, "cloud_cleanup_confirmed").await;
        let prior =
            c.f.d
                .store
                .job(&c.f.owner, &c.f.job)
                .await
                .expect("read delivered job");
        assert_eq!(prior.execution_state, "succeeded");
        assert!(prior.charge.expect("delivered charge").0.units() > 0);
        assert_eq!(send(&key, input.clone()).await.0, 409);
        let original =
            c.f.d
                .store
                .job(&c.f.owner, &c.f.job)
                .await
                .expect("recover original job");
        assert_eq!(
            serde_json::to_value(original).expect("encode original"),
            serde_json::to_value(prior).expect("encode prior")
        );
        assert_eq!(current(&app, &key).await["mode"], "enabled");
        let facts:(i64,i64,i64)=sqlx::query_as("SELECT (SELECT count(*) FROM job_response_commits WHERE job_id=$1),
          (SELECT count(*) FROM job_settlements WHERE job_id=$1),(SELECT count(*) FROM job_cleanup_releases WHERE job_id=$1)")
          .bind(&c.f.job).fetch_one(pool).await.expect("read interrupt result");
        assert_eq!(facts, (1, 1, 0));
        // An old confirmation must also fail *during* a replacement task,
        // even though neither policy revision nor connection changed.
        let original_job = c.f.job.clone();
        replace_input(&mut c).await;
        let next_quote = quote_http(&c, &quote_request(&c, 32)).await;
        submit(&mut c, &next_quote).await;
        assert_ne!(original_job, c.f.job);
        host::ready_model(root.path()).await;
        let next = current(&app, &key).await;
        assert_eq!(next["node_version"], status["node_version"]);
        assert_eq!(next["revision"], status["revision"]);
        assert_ne!(
            next["interrupt_token"]
                .as_str()
                .expect("next interrupt token"),
            token
        );
        assert_eq!(send(&key, input.clone()).await.0, 409);
        assert_eq!(current(&app, &key).await, next);
        host::event(&mut events, "response_committed").await;
        host::event(&mut events, "cloud_cleanup_confirmed").await;
        let replacement =
            c.f.d
                .store
                .job(&c.f.owner, &c.f.job)
                .await
                .expect("read replacement job");
        assert_eq!(replacement.execution_state, "succeeded");
        assert_eq!(replacement.settlement_state, "settled");
        assert!(replacement.charge.expect("replacement charge").0.units() > 0);
        println!(
            "PERSONAL_INTERRUPT same_connection_replacement=true old_intent_refused=1 new_task_delivered=1"
        );
        println!(
            "PERSONAL_INTERRUPT delivery_first=true stale_refused=1 settlements=1 cleanup_releases=0"
        );
    } else {
        // Hold only cleanup receipt insertion. Even if the model exits before
        // the next request, no resource or wallet may be released yet.
        let mut barrier = pool.begin().await.expect("start ordering barrier");
        sqlx::query("LOCK TABLE worker_cpu_cleanup_receipts IN SHARE MODE")
            .execute(&mut *barrier)
            .await
            .expect("lock job");
        let start = std::time::Instant::now();
        let one = send(&key, input.clone()).await;
        assert_eq!(one.0, 200);
        assert_eq!(one.1["revision"], "1");
        let stopped = current(&app, &key).await;
        assert_eq!(stopped["mode"], "paused");
        assert_eq!(stopped["ready"], false);
        assert!(stopped.get("interrupt_token").is_none());
        let before: (String, i64, i64) = sqlx::query_as(
            "SELECT j.execution_state,b.reserved,
              (SELECT count(*) FROM job_cleanup_releases WHERE job_id=j.job_id)
              FROM jobs j JOIN budget_roots b USING(root_budget_id) WHERE j.job_id=$1",
        )
        .bind(&c.f.job)
        .fetch_one(pool)
        .await
        .expect("inspect wait state");
        assert_eq!(before.0, "cancelling");
        assert_eq!(stopped["occupancy"], "stopping");
        assert!(before.1 > 0);
        assert_eq!(before.2, 0);
        let (code, view) = call(&app, &manage, "GET", PATH, Value::Null, "").await;
        assert_eq!(code, 200);
        assert_eq!(view["data"][0]["can_resume"], false);
        assert!(view["data"][0].get("interrupt_token").is_none());
        barrier.commit().await.expect("release barrier");
        let (two, three) = tokio::join!(send(&key, input.clone()), send(&key, input.clone()));
        assert_eq!(one, two);
        assert_eq!(one, three);
        assert_eq!(send(&key, wrong).await.0, 409);
        println!("PERSONAL_INTERRUPT cleanup_pending=true held=true can_resume=false");
        tokio::time::timeout(
            Duration::from_secs(10),
            host::event(&mut events, "cloud_cleanup_confirmed"),
        )
        .await
        .expect("read interruption response");
        host::stopped(root.path());
        let elapsed = start.elapsed().as_millis();
        assert!(elapsed <= 10000, "cleanup latency {elapsed} ms");
        let result =
            c.f.d
                .store
                .job(&c.f.owner, &c.f.job)
                .await
                .expect("read cancelled job");
        assert_eq!(result.execution_state, "cancelled");
        assert_eq!(result.settlement_state, "settled");
        assert_eq!(result.charge.expect("cancelled charge").0.units(), 0);
        assert_eq!(send(&key, input.clone()).await, one);
        let facts: (i64, i64, i64, i64, i64) = sqlx::query_as(
            "SELECT (SELECT count(*) FROM job_usage_facts WHERE job_id=$1),
         (SELECT count(*) FROM job_cleanup_releases WHERE job_id=$1),
         (SELECT count(*) FROM worker_cpu_cleanup_receipts WHERE job_id=$1),
         (SELECT count(*) FROM personal_supply_changes WHERE node_id=$2 AND action='interrupt'),
         (SELECT count(*) FROM job_response_commits WHERE job_id=$1)",
        )
        .bind(&c.f.job)
        .bind(&c.f.d.node)
        .fetch_one(pool)
        .await
        .expect("inspect cleanup");
        assert_eq!(facts, (0, 1, 1, 1, 0));
        let wallet: (i64, i64) =
            sqlx::query_as("SELECT gift,reserved_gift FROM wallets WHERE owner_id=$1")
                .bind(&c.f.owner)
                .fetch_one(pool)
                .await
                .expect("inspect release");
        assert_eq!(wallet, (1000, 0));
        let after = current(&app, &key).await;
        assert_eq!(after["occupancy"], "idle");
        assert_eq!(after["mode"], "paused");
        println!(
            "PERSONAL_INTERRUPT cancellation_first=true cleanup_ms={elapsed} attempts_closed=1 release=1 charge=0 duplicates=0"
        );
    }
    assert_eq!(
        call(&app, &key, "DELETE", PAIR, Value::Null, "").await.0,
        204
    );
    assert_eq!(send(&key, input).await.0, 401);
    assert_eq!(
        call(&app, &manage, "DELETE", MANAGE, Value::Null, "")
            .await
            .0,
        204
    );
    assert_eq!(
        call(&app, &other, "DELETE", PAIR, Value::Null, "").await.0,
        204
    );
    host::terminate(&mut worker).await;
    server.stop().await;
    c.f.objects.drain().await.expect("drain objects");
    c.meter.shutdown().await.expect("stop meter");
}

#[tokio::test]
async fn provider_interrupt_closes_original_attempt_and_releases_once() {
    exercise(false, "client-dj").await;
}

#[tokio::test]
async fn provider_interrupt_cannot_reverse_a_completed_delivery() {
    exercise(true, "client-dk").await;
}
