//! The only identity substitutions are disposable local session/grant rows.
//! Both reviewers use the production personal HTTP handlers and PostgreSQL.
use super::*;
use orange_control_plane::auth::random_secret;

async fn issue(c: &Case, person: &str, owner: &str) -> (String, String) {
    let pool = c.f.d.store.pool();
    let session = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
      SELECT $1,$2,$3,$4,t,t+1800,t+3600 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
        .bind(hash_secret(&random_secret())).bind(&session).bind(person).bind(random_secret()).execute(pool).await.expect("personal session");
    let id = Uuid::new_v4().to_string();
    let token = format!("od1.{id}.{}", "b".repeat(64));
    sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
        VALUES ($1::text::uuid,$2,$3,$4,$5,floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,'delivery:review')")
        .bind(&id).bind(session).bind(person).bind(owner).bind(hash_secret(&token)).execute(pool).await.expect("pair");
    sqlx::query("INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
        SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-180,expires_unix+400,desktop_scope FROM personal_job_pairings
        WHERE pairing_id=$1::text::uuid").bind(&id).execute(pool).await.expect("issue");
    (token, id)
}
async fn http(c: &Case, token: &str, body: Option<&Value>) -> (u16, Value) {
    let app = orange_control_plane::auth::routes::router(c.f.identity.clone());
    let mut b = axum::http::Request::builder()
        .uri("/api/v1/automation/delivery-reviews")
        .header("authorization", format!("Bearer {token}"))
        .header("content-type", "application/json");
    if let Some(v) = body {
        b = b
            .method("POST")
            .header("idempotency-key", v["ticket"].as_str().expect("ticket"));
    }
    let req = b
        .body(axum::body::Body::from(
            serde_json::to_vec(&body).expect("body"),
        ))
        .expect("request");
    let result = app.oneshot(req).await.expect("router");
    assert_eq!(result.headers()["cache-control"], "no-store");
    let status = result.status().as_u16();
    let bytes = axum::body::to_bytes(result.into_body(), 32768)
        .await
        .expect("bounded response");
    (status, serde_json::from_slice(&bytes).expect("JSON"))
}
fn command(v: &Value, position: &str) -> Value {
    json!({"ticket":v["ticket"],"basis":v["basis"],"position":position,"confirmed":true})
}
pub(super) async fn exercise(c: &Case, order: &str, job: &str, invocation: &str, category: &str) {
    let pool = c.f.d.store.pool();
    let ledger = || async {
        sqlx::query_as::<_,(i64,i64,i64,i64,i64)>("SELECT (SELECT count(*) FROM ledger_transactions),
        (SELECT count(*) FROM ledger_entries),w.gift,w.reserved_gift,v.pending_earned FROM wallets w JOIN wallets v ON v.owner_id=$1 WHERE w.owner_id=$2")
        .bind(&c.f.d.owner).bind(&c.f.owner).fetch_one(pool).await.expect("snapshot")
    };
    let before = ledger().await;
    let assessment = format!("assessment/{invocation}");
    let begin = json!({"job_id":job,"action":category,"confirmed":true});
    let opened = call(c, order, &assessment, Some(invocation), &begin).await;
    assert_eq!(opened.0, 200, "{}", opened.1);
    assert_eq!(opened.1["review"]["status"], "needs_review");
    assert_eq!(operator(&["report"])["open_reviews"], 1);
    if let Some(desktop) = std::env::var_os("ORANGE_TRIAL_DESKTOP") {
        assert_eq!(category, "quality");
        desktop_flow(c, desktop).await;
        assert_eq!(
            call(c, order, &assessment, None, &Value::Null).await.1["review"]["status"],
            "resolved"
        );
        assert_eq!(ledger().await, before);
        assert_eq!(operator(&["report"])["resolved_reviews"], 1);
        println!(
            "DIALOGUE_UI privateTLS=true requester=true supplier=true ledger_changes=0 identityFixture=true"
        );
        return;
    }
    let (buyer, _) = issue(c, &c.f.user, &c.f.owner).await;
    let (supplier, grant) = issue(c, &c.f.d.user, &c.f.d.owner).await;
    assert_eq!(http(c, order, None).await.0, 401);
    assert_eq!(call(c, &buyer, "budgets", None, &Value::Null).await.0, 401);
    let pending = http(c, &supplier, None).await;
    assert_eq!(pending.0, 200, "{}", pending.1);
    let s = &pending.1["items"][0];
    assert_eq!(s["ticket"], opened.1["review"]["ticket"]);
    assert_eq!(s["party"], "supplier");
    assert_eq!(s["verified"], true);
    assert_eq!(s["charge"], opened.1["evidence"]["charge"]);
    assert_eq!(pending.1["user_id"], c.f.d.user);
    assert_eq!(pending.1["owner_id"], c.f.d.owner);
    let raw = s.to_string();
    for restricted in [
        job,
        invocation,
        &c.f.owner,
        &c.f.user,
        &c.f.d.owner,
        &c.f.d.user,
        "Say a short greeting",
        "response_digest",
        "node_id",
    ] {
        assert!(!raw.contains(restricted), "unexpected private data");
    }
    let original = http(c, &buyer, None).await.1["items"][0].clone();
    assert_eq!(original["party"], "requester");
    assert_ne!(original["basis"], s["basis"]);
    assert_eq!(
        http(c, &buyer, Some(&command(&original, "agree"))).await.0,
        409
    );
    let agree = category == "quality";
    let answer = command(
        s,
        if agree {
            "acknowledge_issue"
        } else {
            "stand_by_delivery"
        },
    );
    let mut wrong = answer.clone();
    wrong["ticket"] = json!(Uuid::new_v4().to_string());
    assert_eq!(http(c, &supplier, Some(&wrong)).await.0, 404);
    wrong = answer.clone();
    wrong["confirmed"] = json!(false);
    assert_eq!(http(c, &supplier, Some(&wrong)).await.0, 422);
    assert_eq!(http(c, &buyer, Some(&answer)).await.0, 403);
    let (a, b) = tokio::join!(
        http(c, &supplier, Some(&answer)),
        http(c, &supplier, Some(&answer))
    );
    assert_eq!(a.0, 200, "{}", a.1);
    assert_eq!(a, b);
    assert_eq!(a.1["item"]["state"], "answered");
    assert_eq!(
        http(c, &buyer, Some(&command(&original, "agree"))).await.0,
        409
    );
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(grant)
        .execute(pool)
        .await
        .expect("revoke supplier");
    assert_eq!(http(c, &supplier, None).await.0, 401);
    assert_eq!(http(c, &supplier, Some(&answer)).await.0, 401);
    let shown = http(c, &buyer, None).await.1["items"][0].clone();
    assert_eq!(shown["supplier_position"], answer["position"]);
    let decide = command(&shown, if agree { "agree" } else { "contest" });
    let (a, b) = tokio::join!(
        http(c, &buyer, Some(&decide)),
        http(c, &buyer, Some(&decide))
    );
    assert_eq!(a.0, 200, "{}", a.1);
    assert_eq!(a, b);
    assert_eq!(
        a.1["item"]["state"],
        if agree { "resolved" } else { "contested" }
    );
    assert_eq!(
        http(
            c,
            &buyer,
            Some(&command(&shown, if agree { "contest" } else { "agree" }))
        )
        .await
        .0,
        409
    );
    assert_eq!(
        operator(&["report"])["open_reviews"],
        if agree { 0 } else { 1 }
    );
    let summary = operator(&["report"]);
    assert_eq!(summary["unmatched_receipts"], 0);
    assert_eq!(summary["resolved_reviews"], if agree { 1 } else { 0 });
    assert_eq!(summary["contested_reviews"], if agree { 0 } else { 1 });
    let withdraw = json!({"job_id":job,"action":"withdrawn","confirmed":true,"ticket":s["ticket"]});
    assert_eq!(
        call(c, order, &assessment, Some(invocation), &withdraw)
            .await
            .0,
        if agree { 409 } else { 200 }
    );
    let status = if agree { "resolved" } else { "withdrawn" };
    assert_eq!(
        call(c, order, &assessment, None, &Value::Null).await.1["review"]["status"],
        status
    );
    assert_eq!(http(c, &buyer, None).await.1["items"][0]["state"], status);
    assert_eq!(ledger().await, before);
    let positions: i64 =
        sqlx::query_scalar("SELECT count(*) FROM personal_review_positions WHERE job_id=$1")
            .bind(job)
            .fetch_one(pool)
            .await
            .expect("count");
    assert_eq!(positions, 2);
    println!(
        "DIALOGUE category={category} outcome={status} contest_observed={} positions=2 ledger_changes=0 stale_refused=true revoked=true",
        !agree
    );
}

async fn desktop_flow(c: &Case, desktop: std::ffi::OsString) {
    use std::os::unix::fs::PermissionsExt;
    let pool = c.f.d.store.pool();
    let database: String = sqlx::query_scalar("SELECT current_database()")
        .fetch_one(pool)
        .await
        .expect("database");
    assert!(database.starts_with("orange_trial_"));
    let dir = tempfile::Builder::new()
        .prefix("oa-dialogue-")
        .tempdir_in("/private/tmp")
        .expect("private directory");
    std::fs::set_permissions(dir.path(), std::fs::Permissions::from_mode(0o700))
        .expect("owner access");
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0")
        .await
        .expect("loopback");
    let port = listener.local_addr().expect("address").port();
    let api = orange_control_plane::auth::routes::router(c.f.identity.clone());
    let service = tokio::spawn(async move { axum::serve(listener, api).await });
    let script = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../server/scripts/review_desktop.py");
    let mut child =
        std::process::Command::new(std::env::var_os("ORANGE_TEST_PYTHON").expect("python"));
    child.env_clear();
    for field in ["PATH", "HOME", "USER", "TMPDIR", "LANG", "DEVELOPER_DIR"] {
        if let Some(value) = std::env::var_os(field) {
            child.env(field, value);
        }
    }
    let mut process = child
        .arg("-B")
        .arg(script)
        .arg(dir.path())
        .arg(port.to_string())
        .arg(desktop)
        .arg(std::env::var_os("ORANGE_TRIAL_BRIDGE").expect("paired library"))
        .spawn()
        .expect("driver");
    let start = tokio::time::Instant::now();
    for (role, user, owner) in [
        ("supplier", &c.f.d.user, &c.f.d.owner),
        ("requester", &c.f.user, &c.f.owner),
    ] {
        let path = dir.path().join(format!("{role}.json"));
        while !path.exists() {
            assert!(
                process.try_wait().expect("status").is_none(),
                "desktop driver exited before pairing"
            );
            assert!(start.elapsed().as_secs() < 330);
            tokio::time::sleep(std::time::Duration::from_millis(60)).await;
        }
        let data: Value =
            serde_json::from_slice(&std::fs::read(&path).expect("challenge")).expect("json");
        let id = data["grant"].as_str().expect("id");
        let verifier = data["verifier"].as_str().expect("digest");
        let proof = Uuid::new_v4().simple().to_string();
        let session = Uuid::new_v4().to_string();
        sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
          SELECT $1,$2,$3,$4,t,t+1800,t+3600 FROM (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint t)x")
            .bind(hash_secret(&random_secret())).bind(&session).bind(user).bind(random_secret()).execute(pool).await.expect("private session");
        sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope,proof_hash)
            VALUES ($1::text::uuid,$2,$3,$4,$5,floor(extract(epoch FROM clock_timestamp()))::bigint+180,false,'delivery:review',$6)")
            .bind(id).bind(session).bind(user).bind(owner).bind(verifier).bind(hash_secret(&proof)).execute(pool).await.expect("test pairing pending");
        let temp = dir.path().join("pending");
        std::fs::write(&temp, proof).expect("fixture proof");
        std::fs::rename(temp, dir.path().join(format!("{role}.proof")))
            .expect("publish test proof");
    }
    let status = tokio::task::spawn_blocking(move || process.wait())
        .await
        .expect("join")
        .expect("driver");
    service.abort();
    let _ = service.await;
    assert!(status.success());
    let revoked:i64=sqlx::query_scalar("SELECT count(*) FROM personal_job_grants WHERE desktop_scope='delivery:review' AND revoked").fetch_one(pool).await.expect("withdrawals");
    assert_eq!(revoked, 2);
}
