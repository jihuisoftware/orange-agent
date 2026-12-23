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

#[cfg(feature = "processing-domain-pricing-tests")]
#[tokio::test]
async fn authenticated_capacity_and_metered_quote_require_the_same_approved_site() {
    let ops = Store::connect(&std::env::var("ORANGE_TEST_DATABASE_URL").expect("PG fixture"))
        .await
        .expect("operations DB");
    let writer = Store::connect(
        &std::env::var("ORANGE_INFERENCE_WRITER_DATABASE_URL").expect("restricted writer"),
    )
    .await
    .expect("restricted DB");
    let login: String = sqlx::query_scalar("SELECT session_user::text")
        .fetch_one(writer.pool())
        .await
        .expect("writer login");
    let provider = device_in(writer, "client-eh").await;
    let mut c = setup_priced_for_device(provider).await;
    region(&c.f.d, "jp").await.expect("set provider region");
    let server = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (mut connection, mut node, mut journal) = idle(&c, &server).await;
    let owner = &c.f.owner;
    sqlx::query("SELECT orange_authority.hold($1,0,repeat('a',64))")
        .bind(owner)
        .execute(ops.pool())
        .await
        .expect("fence buyer");
    sqlx::query("INSERT INTO orange_authority.inference_policies VALUES($1,'us',1,'dev',ARRAY['jp'],repeat('c',64))")
        .bind(owner).execute(ops.pool()).await.expect("grant target region");
    sqlx::query("SELECT orange_authority.activate($1,0,repeat('a',64),'us',1,$2,repeat('b',64))")
        .bind(owner)
        .bind(&login)
        .execute(ops.pool())
        .await
        .expect("activate buyer");
    let model = &c.f.request.model_version;
    let purchase = terms(&c);
    let initial = facts(&c).await;
    assert!(catalog(&c, "jp", model, 990).await.is_empty());
    let (status, rejected) = request(&c, &purchase).await;
    assert_eq!(status, 409, "{rejected}");
    assert_eq!(rejected["code"], "INFERENCE_ROUTE_UNAVAILABLE");
    assert_eq!(quote_count(&c).await, 0);
    let id = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO orange_authority.processing_sites VALUES($1::text::uuid,$2,$3,$4,'dev','jp',repeat('e',64),
                 now()-interval '1 second',now()+interval '40 minutes',NULL)")
        .bind(&id).bind(&c.f.d.node).bind(&c.f.d.owner).bind(&c.f.d.fingerprint).execute(ops.pool()).await.expect("reviewed recipient");
    let offers = catalog(&c, "jp", model, 990).await;
    assert!(
        offers
            .iter()
            .any(|offer| offer["price"]["node_id"] == c.f.d.node)
    );
    let (ok, quote) = request(&c, &purchase).await;
    assert_eq!(ok, 201, "{quote}");
    assert_eq!(request(&c, &purchase).await, (ok, quote));
    assert_eq!(quote_count(&c).await, 1);
    assert_eq!(facts(&c).await, initial);
    sqlx::query("UPDATE orange_authority.processing_sites SET revoked_at=now() WHERE evidence_id=$1::text::uuid")
        .bind(id).execute(ops.pool()).await.expect("withdraw site");
    assert!(catalog(&c, "jp", model, 990).await.is_empty());
    let fresh = terms(&c);
    let (status, body) = request(&c, &fresh).await;
    assert_eq!(status, 409, "{body}");
    assert_eq!(body["code"], "INFERENCE_ROUTE_UNAVAILABLE");
    assert_eq!(quote_count(&c).await, 1);
    // Even an opted-in direct-storage Worker must use the authenticated channel for managed inputs.
    assert!(std::env::var("ORANGE_WORKER_ARTIFACT_DOWNLOAD_ORIGIN").is_ok());
    let renewed = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO orange_authority.processing_sites VALUES($1::text::uuid,$2,$3,$4,'dev','jp',repeat('f',64),
                 now()-interval '1 second',now()+interval '40 minutes',NULL)")
        .bind(&renewed).bind(&c.f.d.node).bind(&c.f.d.owner).bind(&c.f.d.fingerprint).execute(ops.pool()).await.expect("new independent evidence");
    let (issued, reply) = request(&c, &fresh).await;
    assert_eq!(issued, 201, "{reply}");
    let current: TextQuoteView =
        serde_json::from_value(reply["quote"].clone()).expect("metered quote");
    submit(&mut c, &current).await;
    let record = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let poll = connection
                .poll_execution("routed-input", &mut node, &mut journal)
                .await
                .expect("assignment poll");
            if let Some(record) = poll.assignment {
                break record;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("routed offer");
    let (mut local_broker, supervisor) = broker(&c.f).await;
    connection
        .reserve_execution(
            &mut journal,
            &mut local_broker,
            &supervisor,
            "cpu",
            &record.command_id,
        )
        .expect("local slot");
    let started = connection
        .authorize_execution(&mut journal, &mut node, "routed-input", &record.command_id)
        .await
        .expect("authorized start")
        .confirm(&mut journal, &mut local_broker, &supervisor)
        .expect("local start");
    let original = assignment(&c.f).await;
    let mut raw = server
        .client(Some(&c.f.d.certificate))
        .await
        .expect("authenticated data client");
    let capability = worker::InputDownloadRequest {
        protocol_version: 1,
        session_id: connection.identity().session_id.clone(),
        lease: original.lease.clone(),
        command_id: record.command_id.clone(),
        artifact: Some(original.input_artifacts[0].clone()),
        verify_only: false,
    };
    let refused = raw
        .authorize_input_download(capability.clone())
        .await
        .expect_err("bearer input must not be issued");
    assert_eq!(refused.code(), tonic::Code::FailedPrecondition);
    assert_eq!(
        refused
            .metadata()
            .get(orange_protocol::worker_capabilities::INPUT_TRANSPORT_HEADER)
            .expect("route hint")
            .to_str()
            .expect("metadata"),
        orange_protocol::worker_capabilities::SESSION_INPUT_RANGES
    );
    let fetched = connection
        .fetch_model_input(&mut journal, &started, &record.command_id)
        .await
        .expect("direct-configured Worker reads real mTLS ranges");
    assert_eq!(
        request_digest("model-request-v1", &fetched).expect("projection"),
        current.request_projection_digest
    );
    let grants: i64 =
        sqlx::query_scalar("SELECT count(*) FROM worker_input_download_grants WHERE attempt_id=$1")
            .bind(&original.lease.as_ref().expect("lease").attempt_id)
            .fetch_one(ops.pool())
            .await
            .expect("download grants");
    assert_eq!(grants, 0);
    sqlx::query("UPDATE orange_authority.processing_sites SET revoked_at=now() WHERE evidence_id=$1::text::uuid")
        .bind(renewed).execute(ops.pool()).await.expect("withdraw after actual input");
    let rejected = raw
        .authorize_input_download(capability)
        .await
        .expect_err("withdrawn input");
    assert!(
        rejected
            .metadata()
            .get(orange_protocol::worker_capabilities::INPUT_TRANSPORT_HEADER)
            .is_none()
    );
    let revoked = raw
        .read_input(worker::InputReadRequest {
            session_id: connection.identity().session_id.clone(),
            lease: original.lease,
            artifact_id: original.input_artifacts[0].artifact_id.clone(),
            version_id: original.input_artifacts[0].version_id.clone(),
            offset: 0,
            max_bytes: 32768,
        })
        .await;
    assert!(revoked.is_err());
    connection.close();
    server.stop().await;
    c.meter.shutdown().await.expect("meter shutdown");
    c.f.objects.drain().await.expect("object writer drained");
}

#[cfg(feature = "processing-domain-pricing-tests")]
async fn wait_for_market_membership_reader(pool: &sqlx::PgPool, blocker: i32) {
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let waiting: bool = sqlx::query_scalar(
                "SELECT EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database()
                    AND wait_event_type='Lock' AND $1=ANY(pg_blocking_pids(pid))
                    AND position('FROM memberships WHERE organization_id' IN query)>0)",
            )
            .bind(blocker)
            .fetch_one(pool)
            .await
            .expect("observe the actual market membership reader");
            if waiting {
                return;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    })
    .await
    .expect("market read did not reach its membership lock");
}

#[cfg(feature = "processing-domain-pricing-tests")]
#[tokio::test]
async fn scoped_market_uses_team_domains_and_rechecks_membership_without_reserving_funds() {
    let ops = Store::connect(&std::env::var("ORANGE_TEST_DATABASE_URL").expect("development DB"))
        .await
        .expect("ops");
    let writer =
        Store::connect(&std::env::var("ORANGE_INFERENCE_WRITER_DATABASE_URL").expect("market DB"))
            .await
            .expect("application");
    let login: String = sqlx::query_scalar("SELECT session_user::text")
        .fetch_one(writer.pool())
        .await
        .expect("login");
    let c = setup_priced_for_device(device_in(writer, "client-ei").await).await;
    region(&c.f.d, "jp").await.expect("provider site");
    let server = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (connection, _, _) = idle(&c, &server).await;
    let org = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
        .bind(&org)
        .execute(ops.pool())
        .await
        .expect("team owner");
    sqlx::query(
        "INSERT INTO organizations(organization_id,name) VALUES($1,'Regional market test')",
    )
    .bind(&org)
    .execute(ops.pool())
    .await
    .expect("organization");
    sqlx::query("INSERT INTO memberships(organization_id,user_id,role) VALUES($1,$2,'billing')")
        .bind(&org)
        .bind(&c.f.user)
        .execute(ops.pool())
        .await
        .expect("read-only finance member");
    for (owner, domain, allow) in [(&c.f.owner, "hk", "hk"), (&org, "us", "jp")] {
        sqlx::query("SELECT orange_authority.hold($1,0,repeat('a',64))")
            .bind(owner)
            .execute(ops.pool())
            .await
            .expect("hold");
        sqlx::query("INSERT INTO orange_authority.inference_policies VALUES($1,$2,9007199254740993,'dev',ARRAY[$3::text],repeat('d',64))").bind(owner).bind(domain).bind(allow).execute(ops.pool()).await.expect("per-account permission");
        sqlx::query("SELECT orange_authority.activate($1,0,repeat('a',64),$2,9007199254740993,$3,repeat('b',64))").bind(owner).bind(domain).bind(&login).execute(ops.pool()).await.expect("activate");
    }
    let site = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO orange_authority.processing_sites VALUES($1::text::uuid,$2,$3,$4,'dev','jp',repeat('e',64),now()-interval '1 second',now()+interval '30 minutes',NULL)")
        .bind(site).bind(&c.f.d.node).bind(&c.f.d.owner).bind(&c.f.d.fingerprint).execute(ops.pool()).await.expect("reviewed site");
    let args = format!(
        "?region_id=jp&model_version={}&estimated_input_units=11&output_limit=32&max_amount=990",
        c.f.request.model_version
    );
    let base = format!("/api/v1/owners/{org}");
    let personal = format!("/api/v1/owners/{}", c.f.owner);
    let before = facts(&c).await;
    let empty = serde_json::Value::Null;
    let (status, legacy) = http(&c, "GET", "/api/v1/text-prices", None, empty.clone()).await;
    assert_eq!(status, 200);
    assert!(legacy.as_array().expect("legacy price list").is_empty());
    assert!(
        catalog(&c, "jp", &c.f.request.model_version, 990)
            .await
            .is_empty()
    );
    let (_, own) = http(
        &c,
        "GET",
        &format!("{personal}/text-capacity{args}"),
        None,
        empty.clone(),
    )
    .await;
    assert_eq!(own["authority"]["home_domain"], "hk");
    assert!(
        own["capacity"]["candidates"]
            .as_array()
            .expect("personal candidates")
            .is_empty()
    );
    let (ok, quote_list) = http(
        &c,
        "GET",
        &format!("{base}/text-prices"),
        None,
        empty.clone(),
    )
    .await;
    assert_eq!(ok, 200);
    assert_eq!(quote_list["authority"]["owner_id"], org);
    assert_eq!(
        quote_list["authority"]["policy_version"],
        "9007199254740993"
    );
    assert!(
        quote_list["prices"]
            .as_array()
            .expect("authorized prices")
            .iter()
            .any(|p| p["price_version"] == c.price)
    );
    let (code, view) = http(
        &c,
        "GET",
        &format!("{base}/text-capacity{args}"),
        None,
        empty.clone(),
    )
    .await;
    assert_eq!(code, 200);
    assert_eq!(view["authority"], quote_list["authority"]);
    assert!(
        view["capacity"]["candidates"]
            .as_array()
            .expect("team candidates")
            .iter()
            .any(|p| p["price"]["node_id"] == c.f.d.node)
    );
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/owner-market.v1.json"
    ))
    .expect("published schema");
    let schema = jsonschema::validator_for(&schema).expect("offline market contract");
    assert!(schema.is_valid(&view) && schema.is_valid(&quote_list));
    assert!(serde_json::from_value::<orange_protocol::pricing::OwnerTextCapacity>(view).is_ok());
    assert!(
        serde_json::from_value::<orange_protocol::pricing::OwnerTextPrices>(quote_list).is_ok()
    );
    let (invalid, _) = http(
        &c,
        "GET",
        &format!("{base}/text-prices?owner=elsewhere"),
        None,
        empty.clone(),
    )
    .await;
    assert_eq!(invalid, 422);
    let (foreign, _) = http(
        &c,
        "GET",
        &format!("/api/v1/owners/{}/text-capacity{args}", c.f.d.owner),
        None,
        empty.clone(),
    )
    .await;
    assert_eq!(foreign, 403);
    assert_eq!(
        http(
            &c,
            "GET",
            &format!("{base}/text-capacity{args}&owner=elsewhere"),
            None,
            empty.clone()
        )
        .await
        .0,
        422
    );
    sqlx::query("UPDATE memberships SET role='viewer' WHERE organization_id=$1 AND user_id=$2")
        .bind(&org)
        .bind(&c.f.user)
        .execute(ops.pool())
        .await
        .expect("viewer");
    assert_eq!(
        http(
            &c,
            "GET",
            &format!("{base}/text-prices"),
            None,
            empty.clone()
        )
        .await
        .0,
        200
    );
    // The session transaction has already taken its snapshot when it waits on membership.
    // Switching the policy while it waits must not mix that snapshot's epoch and today's offers.
    let mut boundary = ops
        .pool()
        .begin()
        .await
        .expect("hold membership for a routing change");
    sqlx::query("SELECT role FROM memberships WHERE organization_id=$1 AND user_id=$2 FOR UPDATE")
        .bind(&org)
        .bind(&c.f.user)
        .fetch_one(&mut *boundary)
        .await
        .expect("membership row");
    let blocker: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *boundary)
        .await
        .expect("blocker pid");
    let price_path = format!("{base}/text-prices");
    let switched = async {
        wait_for_market_membership_reader(ops.pool(), blocker).await;
        sqlx::query("SELECT orange_authority.hold($1,1,repeat('c',64))")
            .bind(&org)
            .execute(ops.pool())
            .await
            .expect("freeze team while reader waits");
        boundary
            .commit()
            .await
            .expect("release original membership row");
    };
    let ((old_status, old_prices), ()) =
        tokio::join!(http(&c, "GET", &price_path, None, empty.clone()), switched);
    assert_eq!(old_status, 200);
    assert_eq!(old_prices["authority"]["state"], "active");
    assert!(
        old_prices["prices"]
            .as_array()
            .expect("old offers")
            .iter()
            .any(|v| v["price_version"] == c.price)
    );
    let (_, fenced) = http(
        &c,
        "GET",
        &format!("{base}/text-capacity{args}"),
        None,
        empty.clone(),
    )
    .await;
    assert_eq!(fenced["authority"]["state"], "fenced");
    assert!(
        fenced["capacity"]["candidates"]
            .as_array()
            .expect("frozen candidates")
            .is_empty()
    );
    let mut revocation = ops
        .pool()
        .begin()
        .await
        .expect("open withdrawal transaction");
    sqlx::query("UPDATE memberships SET active=false WHERE organization_id=$1 AND user_id=$2")
        .bind(&org)
        .bind(&c.f.user)
        .execute(&mut *revocation)
        .await
        .expect("withdraw membership");
    let withdrawing: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *revocation)
        .await
        .expect("withdrawal pid");
    let capacity_path = format!("{base}/text-capacity{args}");
    let commit = async {
        wait_for_market_membership_reader(ops.pool(), withdrawing).await;
        revocation.commit().await.expect("commit membership loss");
    };
    let ((after_revoke, body), ()) =
        tokio::join!(http(&c, "GET", &capacity_path, None, empty.clone()), commit);
    assert_eq!(after_revoke, 403, "{body}");
    assert!(body.get("capacity").is_none() && body.get("authority").is_none());
    for path in [
        format!("{base}/text-capacity{args}"),
        format!("{base}/text-prices"),
    ] {
        assert_eq!(http(&c, "GET", &path, None, empty.clone()).await.0, 403);
    }
    assert_eq!(facts(&c).await, before);
    assert_eq!(quote_count(&c).await, 0);
    let effects:i64=sqlx::query_scalar("SELECT (SELECT count(*) FROM quotes WHERE owner_id=$1)+(SELECT count(*) FROM jobs WHERE owner_id=$1)+(SELECT count(*) FROM ledger_transactions WHERE owner_id=$1)")
        .bind(&org).fetch_one(ops.pool()).await.expect("team effects");
    assert_eq!(effects, 0);
    connection.close();
    server.stop().await;
    c.meter.shutdown().await.expect("meter stopped");
    c.f.objects.drain().await.expect("objects drained");
}

#[cfg(feature = "processing-domain-pricing-tests")]
#[tokio::test]
async fn observed_market_quote_rechecks_after_metering_and_recovers_original_receipt() {
    use orange_protocol::pricing::{CreateOwnerMarketQuote, OwnerMarketQuote};
    let ops = Store::connect(&std::env::var("ORANGE_TEST_DATABASE_URL").expect("ops DB"))
        .await
        .expect("operations");
    let writer =
        Store::connect(&std::env::var("ORANGE_INFERENCE_WRITER_DATABASE_URL").expect("writer DB"))
            .await
            .expect("application");
    let login: String = sqlx::query_scalar("SELECT session_user::text")
        .fetch_one(writer.pool())
        .await
        .expect("login");
    let c = setup_priced_for_device(device_in(writer, "client-ej").await).await;
    region(&c.f.d, "jp").await.expect("register site");
    let server = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (connection, _, _) = idle(&c, &server).await;
    let owner = &c.f.owner;
    let site = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO orange_authority.processing_sites VALUES($1::text::uuid,$2,$3,$4,'dev','jp',repeat('a',64),now()-interval '1 second',now()+interval '30 minutes',NULL)")
        .bind(site).bind(&c.f.d.node).bind(&c.f.d.owner).bind(&c.f.d.fingerprint).execute(ops.pool()).await.expect("site evidence");
    let market = format!("/api/v1/owners/{owner}/text-prices");
    let endpoint = format!("/api/v1/owners/{owner}/market-text-quotes");
    let (status, legacy) = http(&c, "GET", &market, None, serde_json::Value::Null).await;
    assert_eq!(status, 200);
    assert_eq!(legacy["authority"]["state"], "legacy");
    let expected: orange_protocol::owner_authority::AuthorityBinding =
        serde_json::from_value(legacy["authority"].clone()).expect("observed owner");
    let make = || {
        let terms = terms(&c);
        CreateOwnerMarketQuote {
            request: terms.request,
            placement: terms.placement,
            observed_authority: expected.clone(),
        }
    };
    let schema: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/owner-market.v1.json"
    ))
    .expect("market quote schema");
    let wire = jsonschema::validator_for(&schema).expect("offline market quote schema");
    let first = make();
    assert!(wire.is_valid(&json_value(&first)));
    let fresh = make();
    let base_facts = facts(&c).await;
    let (code, receipt) = http(
        &c,
        "POST",
        &endpoint,
        Some(&first.request.request_id),
        json_value(&first),
    )
    .await;
    assert_eq!(code, 201, "{receipt}");
    assert_eq!(receipt["authority"], legacy["authority"]);
    assert!(wire.is_valid(&receipt));
    assert!(serde_json::from_value::<OwnerMarketQuote>(receipt.clone()).is_ok());
    let mut barrier = ops
        .pool()
        .begin()
        .await
        .expect("snapshot after external metering");
    let pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
        .fetch_one(&mut *barrier)
        .await
        .expect("pid");
    let lock = request_digest(
        "user.invocation.lock.v1",
        &(owner.as_str(), c.f.request.invocation_id.as_str()),
    )
    .expect("original invocation lock");
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))")
        .bind(lock)
        .execute(&mut *barrier)
        .await
        .expect("hold commit barrier");
    let change = async {
        tokio::time::timeout(Duration::from_secs(15),async{
            loop{
                let waiting:bool=sqlx::query_scalar("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND $1=ANY(pg_blocking_pids(pid)) AND wait_event='advisory')")
                    .bind(pid).fetch_one(ops.pool()).await.expect("observe quote waiting after metering");
                if waiting{break;}
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        }).await.expect("meter never reached final decision");
        sqlx::query("SELECT orange_authority.hold($1,0,repeat('a',64))")
            .bind(owner)
            .execute(ops.pool())
            .await
            .expect("hold before new epoch");
        sqlx::query("INSERT INTO orange_authority.inference_policies VALUES($1,'us',1,'dev',ARRAY['jp'],repeat('b',64))")
            .bind(owner).execute(ops.pool()).await.expect("consent");
        sqlx::query(
            "SELECT orange_authority.activate($1,0,repeat('a',64),'us',1,$2,repeat('c',64))",
        )
        .bind(owner)
        .bind(&login)
        .execute(ops.pool())
        .await
        .expect("new epoch");
        barrier.commit().await.expect("release quote decision");
    };
    let ((stale, denial), ()) = tokio::join!(
        http(
            &c,
            "POST",
            &endpoint,
            Some(&fresh.request.request_id),
            json_value(&fresh)
        ),
        change
    );
    assert_eq!(stale, 412, "{denial}");
    assert_eq!(denial["code"], "OWNER_MARKET_AUTHORITY_CHANGED");
    assert_eq!(denial["retry_class"], "requote");
    assert_eq!(quote_count(&c).await, 1);
    assert_eq!(
        http(
            &c,
            "POST",
            &endpoint,
            Some(&first.request.request_id),
            json_value(&first)
        )
        .await,
        (201, receipt.clone())
    );
    let (ok, now) = http(&c, "GET", &market, None, serde_json::Value::Null).await;
    assert_eq!(ok, 200);
    assert_eq!(now["authority"]["authority_epoch"], "1");
    let mut changed = json_value(&first);
    changed["observed_authority"] = now["authority"].clone();
    assert_eq!(
        http(
            &c,
            "POST",
            &endpoint,
            Some(&first.request.request_id),
            changed
        )
        .await
        .0,
        409
    );
    let mut authorized = json_value(&fresh);
    authorized["observed_authority"] = now["authority"].clone();
    let (a, b) = tokio::join!(
        http(
            &c,
            "POST",
            &endpoint,
            Some(&fresh.request.request_id),
            authorized.clone()
        ),
        http(
            &c,
            "POST",
            &endpoint,
            Some(&fresh.request.request_id),
            authorized.clone()
        )
    );
    assert_eq!(a.0, 201, "{:?}", a.1);
    assert_eq!(a, b);
    assert_eq!(a.1["authority"], now["authority"]);
    let mut invalid = authorized.clone();
    invalid["observed_authority"]["writer_login"] = serde_json::json!("untrusted");
    assert!(!wire.is_valid(&invalid));
    assert_eq!(
        http(
            &c,
            "POST",
            &endpoint,
            Some(&fresh.request.request_id),
            invalid
        )
        .await
        .0,
        422
    );
    let mut foreign = authorized;
    foreign["observed_authority"]["owner_id"] = serde_json::json!(c.f.d.owner);
    assert_eq!(
        http(
            &c,
            "POST",
            &endpoint,
            Some(&fresh.request.request_id),
            foreign
        )
        .await
        .0,
        422
    );
    assert_eq!(quote_count(&c).await, 2);
    assert_eq!(facts(&c).await, base_facts);
    connection.close();
    server.stop().await;
    c.meter.shutdown().await.expect("stop meter");
    c.f.objects.drain().await.expect("objects drained");
}

#[cfg(feature = "processing-domain-pricing-tests")]
fn json_value<T: serde::Serialize>(data: &T) -> serde_json::Value {
    serde_json::to_value(data).expect("serialize market request")
}
