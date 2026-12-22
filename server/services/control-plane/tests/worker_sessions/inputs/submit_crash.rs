//! Terminate only the submitting transaction suspended by this disposable database's fault trigger.
use super::*;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use tokio::sync::Notify;

async fn snapshot(pool: &sqlx::PgPool, owner: &str) -> String {
    let json: String = sqlx::query_scalar("SELECT jsonb_build_array(
        (SELECT to_jsonb(w) FROM wallets w WHERE owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(b) ORDER BY root_budget_id) FROM budget_roots b WHERE owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(j) ORDER BY job_id) FROM jobs j WHERE owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(t) ORDER BY transaction_id) FROM ledger_transactions t WHERE owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.transaction_id,account) FROM ledger_entries e JOIN ledger_transactions t USING(transaction_id) WHERE t.owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(k) ORDER BY operation,key) FROM idempotency k WHERE owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(o) ORDER BY event_id) FROM outbox o WHERE owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(s) ORDER BY stream_id) FROM event_streams s WHERE owner_id=$1),
        (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.event_id) FROM durable_events e JOIN event_streams s USING(stream_id) WHERE s.owner_id=$1))::text")
        .bind(owner).fetch_one(pool).await.expect("one committed account snapshot");
    hex::encode(Sha256::digest(json.as_bytes()))
}

#[tokio::test]
async fn terminated_submit_transactions_and_a_lost_http_reply_preserve_one_reservation() {
    let url = std::env::var("ORANGE_TEST_DATABASE_URL").expect("disposable database");
    let uri = reqwest::Url::parse(&url).expect("URL");
    assert!(matches!(
        uri.host_str(),
        Some("127.0.0.1" | "localhost" | "[::1]")
    ));
    let name = uri
        .path()
        .strip_prefix("/orange_submit_crash_")
        .expect("dedicated submission crash database");
    assert!(name.len() == 32 && name.bytes().all(|c| c.is_ascii_hexdigit()));
    let f = setup("client-serialization").await;
    let req = pending(&f).await;
    let key = Uuid::new_v4().to_string();
    let pool = f.d.store.pool();
    let baseline = snapshot(pool, &f.owner).await;
    let committed = Arc::new(Notify::new());
    let release = Arc::new(Notify::new());
    let lose_reply = Arc::new(AtomicBool::new(false));
    let app = orange_control_plane::artifacts::http::router(f.identity.clone(), f.objects.clone())
        .layer(axum::middleware::from_fn({
            let committed = committed.clone();
            let release = release.clone();
            let lose_reply = lose_reply.clone();
            move |request: axum::extract::Request, next: axum::middleware::Next| {
                let committed = committed.clone();
                let release = release.clone();
                let lose_reply = lose_reply.clone();
                async move {
                    let response = next.run(request).await;
                    if response.status().is_success() && lose_reply.swap(false, Ordering::SeqCst) {
                        committed.notify_one();
                        release.notified().await;
                    }
                    response
                }
            }
        }));
    let socket = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("owned HTTP socket");
    let endpoint = format!(
        "http://{}/api/v1/owners/{}/jobs",
        socket.local_addr().expect("address"),
        f.owner
    );
    let (stop, stopped) = tokio::sync::oneshot::channel();
    let server = tokio::spawn(async move {
        axum::serve(socket, app)
            .with_graceful_shutdown(async {
                let _ = stopped.await;
            })
            .await
    });
    let mut headers = f.headers.clone();
    headers.insert("idempotency-key", key.parse().expect("key"));
    let submit = || {
        reqwest::Client::builder()
            .no_proxy()
            .build()
            .expect("local HTTP client")
            .post(&endpoint)
            .headers(headers.clone())
            .json(&req)
            .send()
    };
    sqlx::query(
        "CREATE FUNCTION suspend_owned_submit() RETURNS trigger LANGUAGE plpgsql AS $$
                           BEGIN PERFORM pg_advisory_xact_lock(984,115); RETURN NEW; END $$",
    )
    .execute(pool)
    .await
    .expect("owned fault trigger");
    let mut rollback_facts = Vec::new();
    for (timing, operation, table) in [
        ("BEFORE", "UPDATE", "wallets"),
        ("AFTER", "UPDATE", "wallets"),
        ("AFTER", "UPDATE", "budget_roots"),
        ("AFTER", "INSERT", "jobs"),
        ("AFTER", "INSERT", "ledger_transactions"),
        ("AFTER", "INSERT", "idempotency"),
        ("AFTER", "INSERT", "outbox"),
    ] {
        let mut lock = pool.begin().await.expect("fault barrier");
        let owner_pid: i32 = sqlx::query_scalar("SELECT pg_backend_pid()")
            .fetch_one(&mut *lock)
            .await
            .expect("barrier pid");
        sqlx::query("SELECT pg_advisory_xact_lock(984,115)")
            .execute(&mut *lock)
            .await
            .expect("hold barrier");
        let tag = held_tag(&mut lock).await;
        let id = Uuid::parse_str(&f.owner).expect("fixture owner");
        let ddl = format!(
            "CREATE TRIGGER suspend_submit {timing} {operation} ON {table} FOR EACH ROW WHEN (NEW.owner_id='{id}') EXECUTE FUNCTION suspend_owned_submit()"
        );
        sqlx::raw_sql(sqlx::AssertSqlSafe(ddl))
            .execute(pool)
            .await
            .expect("install scoped fault");
        let response = submit();
        tokio::pin!(response);
        tokio::select! {
            () = waiters(pool,tag,1) => (),
            early = &mut response => {
                let response=early.expect("HTTP connection");
                let status=response.status();
                let details:serde_json::Value=response.json().await.expect("HTTP refusal");
                panic!("request ended before {timing} {operation} {table}: {status} {:?}", details.get("code"));
            }
        }
        let terminated:Vec<bool>=sqlx::query_scalar("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname=current_database()
                AND $1=ANY(pg_blocking_pids(pid)) AND wait_event_type='Lock' AND wait_event='advisory'")
            .bind(owner_pid).fetch_all(pool).await.expect("terminate blocked test connection");
        assert_eq!(terminated, vec![true]);
        lock.rollback().await.expect("release barrier");
        let status = response.await.expect("HTTP rejected transaction").status();
        assert_eq!(status, reqwest::StatusCode::SERVICE_UNAVAILABLE);
        let after_rollback = snapshot(pool, &f.owner).await;
        assert_eq!(
            after_rollback, baseline,
            "partial write at {timing} {operation} {table}"
        );
        rollback_facts.push(serde_json::json!({"timing":timing,"action":operation,"table":table,"terminated":terminated.len(),"http_status":status.as_u16(),"account_digest":after_rollback}));
        let ddl = format!("DROP TRIGGER suspend_submit ON {table}");
        sqlx::raw_sql(sqlx::AssertSqlSafe(ddl))
            .execute(pool)
            .await
            .expect("remove scoped fault");
        println!(
            "PASS terminated backend at {timing} {operation} {table}; original wallet, job, postings, outbox and request key intact"
        );
    }
    lose_reply.store(true, Ordering::SeqCst);
    let client = tokio::spawn(submit());
    tokio::time::timeout(Duration::from_secs(15), committed.notified())
        .await
        .expect("handler committed before reply delivery");
    client.abort();
    assert!(
        client
            .await
            .expect_err("HTTP response was held")
            .is_cancelled()
    );
    release.notify_one();
    let effects = snapshot(pool, &f.owner).await;
    assert_ne!(effects, baseline);
    let replay: orange_protocol::JobView = submit()
        .await
        .expect("reconnect")
        .error_for_status()
        .expect("original receipt")
        .json()
        .await
        .expect("Job");
    assert_eq!(replay.execution_state, "queued");
    assert_eq!(replay.reserved.0.units(), 100);
    let counts:(i64,i64,i64,i64,i64,i64)=sqlx::query_as("SELECT
        (SELECT count(*) FROM jobs WHERE owner_id=$1 AND quote_id=$2),
        (SELECT count(*) FROM ledger_transactions WHERE owner_id=$1 AND business_key='reserve:'||$3),
        (SELECT count(*) FROM outbox WHERE owner_id=$1 AND entity_id=$3 AND event_type='job.queued'),
        (SELECT count(*) FROM idempotency WHERE owner_id=$1 AND operation='submit_job' AND key=$4 AND resource_id=$3),
        (SELECT reserved_gift+reserved_earned+reserved_purchased FROM wallets WHERE owner_id=$1),
        (SELECT reserved FROM budget_roots WHERE owner_id=$1 AND root_budget_id=$5)")
        .bind(&f.owner).bind(&req.quote_id).bind(&replay.job_id).bind(&key).bind(&req.root_budget_id)
        .fetch_one(pool).await.expect("durable reservation effects");
    assert_eq!(counts, (1, 1, 1, 1, 100, 100));
    assert_eq!(
        snapshot(pool, &f.owner).await,
        effects,
        "lost HTTP reply triggered a second effect"
    );
    let changed = SubmitJob {
        request_projection_digest: "b".repeat(64),
        ..req.clone()
    };
    let conflict = reqwest::Client::builder()
        .no_proxy()
        .build()
        .expect("local client")
        .post(&endpoint)
        .headers(headers.clone())
        .json(&changed)
        .send()
        .await
        .expect("changed request");
    assert_eq!(conflict.status(), reqwest::StatusCode::CONFLICT);
    assert_eq!(
        snapshot(pool, &f.owner).await,
        effects,
        "a changed payload altered the original hold"
    );
    let fresh = sqlx::PgPool::connect(&url)
        .await
        .expect("new relay connections");
    let queue = orange_control_plane::queue::EventQueue::new(fresh.clone());
    let consumer = Uuid::new_v4().to_string();
    queue
        .subscribe(&consumer, &f.owner, "job.queued")
        .await
        .expect("subscribe");
    let pending: bool = sqlx::query_scalar("SELECT delivered_at IS NULL FROM outbox WHERE owner_id=$1 AND entity_id=$2 AND event_type='job.queued'")
        .bind(&f.owner).bind(&replay.job_id).fetch_one(&fresh).await.expect("durable queued event");
    assert!(
        pending,
        "no active relay when the customer lost the HTTP receipt"
    );
    assert!(
        queue
            .publish_owner(&f.owner, 32)
            .await
            .expect("recover by database scan")
            > 0
    );
    assert_eq!(
        queue
            .publish_owner(&f.owner, 32)
            .await
            .expect("repeat scan"),
        0
    );
    let mut matching = 0;
    while let Some(lease) = queue.claim(&consumer).await.expect("claim recovered event") {
        let delivery = queue
            .begin_delivery(&lease)
            .await
            .expect("verify delivered envelope");
        let event = delivery.event();
        assert_eq!(event.owner_id, f.owner);
        assert_eq!(event.event_type, "job.queued");
        matching += usize::from(event.entity_id == replay.job_id);
        delivery.finish().await.expect("commit delivery once");
    }
    assert_eq!(
        matching, 1,
        "a fresh dispatcher must find the exact queued job once"
    );
    fresh.close().await;
    println!(
        "PASS a fresh outbox relay recovered the queued Job once without an in-process notification"
    );
    if let Some(path) = std::env::var_os("ORANGE_SUBMIT_CRASH_RECEIPT") {
        use std::io::Write;
        let mut file = std::fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(path)
            .expect("new private QA receipt");
        let proof = serde_json::json!({"schema_version":1,"baseline_sha256":baseline,"rollback_facts":rollback_facts,
            "committed_sha256":effects,"jobs":counts.0,"reserve_transactions":counts.1,"queued_events":counts.2,
            "request_keys":counts.3,"wallet_reserved":counts.4.to_string(),"budget_reserved":counts.5.to_string(),
            "replayed_execution_state":replay.execution_state,"recovered_queue_deliveries":matching,
            "changed_payload_status":conflict.status().as_u16()});
        file.write_all(&serde_json::to_vec(&proof).expect("structured observations"))
            .expect("write receipt");
        file.sync_all()
            .expect("keep receipt before fixture cleanup");
    }
    let _ = stop.send(());
    server.await.expect("server task").expect("server shutdown");
    f.objects.drain().await.expect("drain");
    println!(
        "PASS client disconnected after commit and before response; subsequent POST recovered exactly one queued Job and hold"
    );
}
