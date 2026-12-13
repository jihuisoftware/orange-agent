//! Only personal test orders. Actual grant rows, router, PostgreSQL,
//! mTLS and meter. The completion case commits a known candidate.
use super::personal_result::{fetch, grant, place};
use super::*;
use serde_json::{Value, json};

async fn post_cancel(
    c: &Case,
    token: &str,
    path: &str,
    key: &str,
    versions: &[&str],
    data: Value,
) -> (u16, Value) {
    let app =
        orange_control_plane::artifacts::http::router(c.f.identity.clone(), c.f.objects.clone());
    let mut req = axum::http::Request::builder()
        .uri(format!("{path}/cancel"))
        .method("POST")
        .header("authorization", format!("Bearer {token}"))
        .header("content-type", "application/json")
        .header("idempotency-key", key);
    for v in versions {
        req = req.header("x-orange-expected-job-version", *v);
    }
    let response = app
        .oneshot(
            req.body(axum::body::Body::from(data.to_string()))
                .expect("request"),
        )
        .await
        .expect("route");
    assert_eq!(response.headers()["cache-control"], "no-store");
    let code = response.status().as_u16();
    let raw = axum::body::to_bytes(response.into_body(), 16384)
        .await
        .expect("bounded response");
    let value: Value = serde_json::from_slice(&raw).expect("json");
    if code != 200 {
        assert!(value.get("job").is_none());
        assert!(!value.to_string().contains(&c.f.job));
    }
    (code, value)
}

#[tokio::test]
async fn approved_pair_only_and_exactly_once() {
    for (cert, mode) in [
        ("client-aa", "queued"),
        ("client-ab", "running"),
        ("client-ac", "delivered"),
    ] {
        scenario(cert, mode).await;
    }
}
async fn scenario(cert: &str, mode: &str) {
    let mut c = setup_priced(cert).await;
    let pool = c.f.d.store.pool().clone();
    sqlx::query("UPDATE nodes SET region_id='jp' WHERE node_id=$1")
        .bind(&c.f.d.node)
        .execute(&pool)
        .await
        .expect("region");
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (mut connection, mut node, mut journal) = idle(&c, &gateway).await;
    let (_, order) = grant(&c, "text:order", "ot1", &c.f.user, false).await;
    let r = place(&mut c, &order).await;
    let (id, auth) = grant(&c, "text:cancel", "oz1", &c.f.user, false).await;
    let path = format!(
        "/api/v1/automation/text-cancel/orders/{}/jobs/{}",
        r.invocation_id, c.f.job
    );
    let key = Uuid::new_v4().to_string();
    let decision =
        json!({"user_id":c.f.user,"owner_id":c.f.owner,"consent":"cancel_personal_text_v1"});
    let (code, initial) = fetch(&c, &auth, &path, false).await;
    assert_eq!(code, 200, "{initial}");
    assert_eq!(initial["job"]["execution_state"], "queued");
    let version = initial["version"].as_str().expect("revision");
    assert_eq!(fetch(&c, &auth, &path, true).await.0, 401);
    for (scope, prefix, expired) in [
        ("text:order", "ot1", false),
        ("text:result", "oy1", false),
        ("jobs:read", "oj1", false),
        ("text:cancel", "oz1", true),
    ] {
        let (_, wrong) = grant(&c, scope, prefix, &c.f.user, expired).await;
        assert_eq!(fetch(&c, &wrong, &path, false).await.0, 401);
        assert_eq!(
            post_cancel(&c, &wrong, &path, &key, &[version], decision.clone())
                .await
                .0,
            401
        );
    }
    for versions in [&[][..], &["01"], &["-1"], &[version, version]] {
        assert_eq!(
            post_cancel(&c, &auth, &path, &key, versions, decision.clone())
                .await
                .0,
            422
        );
    }
    for (field, v, status) in [
        ("owner_id", "other", 403),
        ("user_id", "other", 403),
        ("consent", "false", 422),
        ("future", "force", 422),
    ] {
        let mut invalid = decision.clone();
        invalid[field] = json!(v);
        assert_eq!(
            post_cancel(&c, &auth, &path, &key, &[version], invalid)
                .await
                .0,
            status
        );
    }
    assert_eq!(
        post_cancel(&c, &auth, &path, "bad", &[version], decision.clone())
            .await
            .0,
        422
    );
    assert_eq!(
        post_cancel(&c, &auth, &path, &key, &["9999"], decision.clone())
            .await
            .0,
        412
    );
    let wrong = path.replace(&r.invocation_id, "another");
    assert_eq!(
        post_cancel(&c, &auth, &wrong, &key, &[version], decision.clone())
            .await
            .0,
        404
    );
    let other = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
        .bind(&other)
        .execute(&pool)
        .await
        .expect("unrelated owner");
    sqlx::query(
        "INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES($1,'test',$1,$1)",
    )
    .bind(&other)
    .execute(&pool)
    .await
    .expect("other user");
    let (_, foreign) = grant(&c, "text:cancel", "oz1", &other, false).await;
    let other_decision =
        json!({"user_id":other,"owner_id":other,"consent":"cancel_personal_text_v1"});
    assert_eq!(fetch(&c, &foreign, &path, false).await.0, 404);
    assert_eq!(
        post_cancel(&c, &foreign, &path, &key, &[version], other_decision)
            .await
            .0,
        404
    );
    assert_eq!(fetch(&c, &auth, &path, false).await.1, initial);
    let count: i64 =
        sqlx::query_scalar("SELECT count(*) FROM idempotency WHERE owner_id=$1 AND key=$2")
            .bind(&c.f.owner)
            .bind(&key)
            .fetch_one(&pool)
            .await
            .expect("audit");
    assert_eq!(count, 0);

    if mode == "queued" {
        // Wait until the authenticated cancel actually blocks on the wallet.
        // Its grant must expire after authentication but before commit.
        let mut lock = pool.begin().await.expect("lock transaction");
        sqlx::query("SELECT owner_id FROM wallets WHERE owner_id=$1 FOR UPDATE")
            .bind(&c.f.owner)
            .fetch_one(&mut *lock)
            .await
            .expect("wallet held");
        let (short_id, short) =
            super::personal_result::grant_seconds(&c, "text:cancel", "oz1", &c.f.user, 2).await;
        let release = async {
            tokio::time::timeout(Duration::from_millis(1600),async{
                loop{
                    let waiting:bool=sqlx::query_scalar("SELECT EXISTS (SELECT FROM pg_stat_activity WHERE datname=current_database() AND pg_backend_pid()=ANY(pg_blocking_pids(pid)))")
                        .fetch_one(&mut *lock).await.expect("server observed lock");
                    if waiting {break;}
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
            }).await.expect("cancel blocked before deadline");
            sqlx::query("SELECT pg_sleep_until(to_timestamp(expires_unix)+interval '30 milliseconds') FROM personal_job_grants WHERE grant_id=$1::text::uuid")
                .bind(&short_id).execute(&mut *lock).await.expect("database deadline");
            lock.rollback().await.expect("unlock");
        };
        let versions = [version];
        let ((status, _), ()) = tokio::join!(
            post_cancel(&c, &short, &path, &key, &versions, decision.clone()),
            release
        );
        assert_eq!(status, 401);
        assert_eq!(fetch(&c, &auth, &path, false).await.1, initial);
        let written: i64 =
            sqlx::query_scalar("SELECT count(*) FROM idempotency WHERE owner_id=$1 AND key=$2")
                .bind(&c.f.owner)
                .bind(&key)
                .fetch_one(&pool)
                .await
                .expect("expired operation");
        assert_eq!(written, 0);
        println!("personal_cancel wallet_lock_expiry=rolled_back");
    }
    if mode != "queued" {
        let response = candidate();
        let h = execute_header(&c, &mut connection, &mut node, &mut journal, &response).await;
        if mode == "delivered" {
            let mut raw = gateway.client(Some(&c.f.d.certificate)).await.expect("TLS");
            raw.commit_output(tokio_stream::iter(output_frames(&h, &response)))
                .await
                .expect("commit");
        }
        assert_eq!(
            post_cancel(&c, &auth, &path, &key, &[version], decision.clone())
                .await
                .0,
            412
        );
    }
    let before = fetch(&c, &auth, &path, false).await.1;
    let current = before["version"].as_str().expect("revision");
    let (code, after) = post_cancel(&c, &auth, &path, &key, &[current], decision.clone()).await;
    assert_eq!(code, 200, "{after}");
    let job = &after["job"];
    match mode {
        "queued" => {
            assert_eq!(job["execution_state"], "cancelled");
            assert_eq!(job["settlement_state"], "settled");
            assert_eq!(job["charge"], "0");
        }
        "running" => {
            assert_eq!(job["execution_state"], "cancelling");
            assert_eq!(job["settlement_state"], "pending");
            assert!(job["charge"].is_null());
        }
        _ => {
            assert_eq!(job["execution_state"], "succeeded");
            assert_ne!(job["charge"], "0");
            assert_eq!(after, before);
        }
    }
    assert_eq!(
        post_cancel(&c, &auth, &path, &key, &[current], decision.clone()).await,
        (200, after.clone())
    );
    assert_eq!(
        post_cancel(&c, &auth, &path, &key, &["99999"], decision.clone())
            .await
            .0,
        409
    );
    assert_eq!(fetch(&c, &auth, &path, false).await, (200, after));
    let (keys,hold,spent):(i64,i64,i64)=sqlx::query_as("SELECT (SELECT count(*) FROM idempotency WHERE owner_id=$1 AND key=$2),reserved,spent FROM budget_roots WHERE root_budget_id=$3")
        .bind(&c.f.owner).bind(&key).bind(&c.budget).fetch_one(&pool).await.expect("budget");
    assert_eq!(keys, 1);
    assert_eq!(hold > 0, mode == "running");
    assert_eq!(spent > 0, mode == "delivered");
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(&id)
        .execute(&pool)
        .await
        .expect("withdraw");
    assert_eq!(
        post_cancel(&c, &auth, &path, &key, &[current], decision)
            .await
            .0,
        401
    );
    assert_eq!(fetch(&c, &auth, &path, false).await.0, 401);
    println!(
        "personal_cancel mode={mode} keys={keys} hold={hold} spent={spent} revoked_replay=denied"
    );
    connection.close();
    gateway.stop().await;
    c.meter.shutdown().await.expect("stop meter");
}
