//! Isolated grants and candidate fixture. Real approval, PostgreSQL, mTLS,
//! 0.5B meter, response commit, object store and authenticated HTTP reads.
use super::personal_order::call;
use super::*;
use orange_protocol::personal_order::{Approval, Consent, Prepare, Review, UploadConsent};
use orange_protocol::pricing::TextPlacement;
use serde_json::{Value, json};

pub(super) async fn grant(
    c: &Case,
    scope: &str,
    prefix: &str,
    user: &str,
    expired: bool,
) -> (String, String) {
    grant_seconds(c, scope, prefix, user, if expired { -10 } else { 540 }).await
}

pub(super) async fn grant_seconds(
    c: &Case,
    scope: &str,
    prefix: &str,
    user: &str,
    seconds: i64,
) -> (String, String) {
    let id = Uuid::new_v4().to_string();
    let token = format!("{prefix}.{id}.{}", "b".repeat(64));
    let pool = c.f.d.store.pool();
    let session = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        VALUES ($1,$2,$3,$4,0,floor(extract(epoch FROM clock_timestamp()))::bigint+3600,floor(extract(epoch FROM clock_timestamp()))::bigint+3600)")
        .bind(hash_secret(&random_secret())).bind(&session).bind(user).bind(random_secret()).execute(pool).await.expect("separate pairing session");
    let count=sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
        SELECT $1::text::uuid,s.session_id,u.user_id,u.personal_owner_id,$2,floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,$3
        FROM user_sessions s JOIN users u USING(user_id) WHERE u.user_id=$4 AND s.session_id=$5")
        .bind(&id).bind(hash_secret(&token)).bind(scope).bind(user).bind(&session).execute(pool).await.expect("pairing").rows_affected();
    assert_eq!(count, 1);
    sqlx::query("INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
        SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-200,expires_unix-180+$2,desktop_scope
        FROM personal_job_pairings WHERE pairing_id=$1::text::uuid")
        .bind(&id).bind(seconds).execute(pool).await.expect("grant");
    (id, token)
}

pub(super) async fn fetch(c: &Case, token: &str, route: &str, browser: bool) -> (u16, Value) {
    let app =
        orange_control_plane::artifacts::http::router(c.f.identity.clone(), c.f.objects.clone());
    let mut req = axum::http::Request::builder()
        .uri(route)
        .header("authorization", format!("Bearer {token}"));
    if browser {
        req = req.header("origin", "https://localhost");
    }
    let res = app
        .oneshot(req.body(axum::body::Body::empty()).expect("request"))
        .await
        .expect("route");
    assert_eq!(res.headers()["cache-control"], "no-store");
    let status = res.status().as_u16();
    let bytes = axum::body::to_bytes(res.into_body(), 131072)
        .await
        .expect("bounded");
    if status != 200 {
        assert!(!String::from_utf8_lossy(&bytes).contains("Hello"));
    }
    (status, serde_json::from_slice(&bytes).expect("json"))
}

pub(super) async fn place(c: &mut Case, order: &str) -> Prepare {
    let r = Prepare {
        user_id: c.f.user.clone(),
        owner_id: c.f.owner.clone(),
        invocation_id: Uuid::new_v4().to_string(),
        root_budget_id: c.budget.clone(),
        price_version: c.price.clone(),
        output_limit: 32,
        prompt: "Say a short greeting.".into(),
        placement: TextPlacement {
            region_id: "jp".into(),
            model_version: c.f.request.model_version.clone(),
            max_amount: "990".to_owned().try_into().expect("ceiling"),
        },
        consent: UploadConsent::UploadSingleMessageForQuoteV1,
    };
    let key = Some(r.invocation_id.as_str());
    let (code, view) = call(c, order, "review", key, &json!(r)).await;
    assert_eq!(code, 200, "{view}");
    let review: Review = serde_json::from_value(view).expect("review");
    let approval = Approval {
        hold: review
            .preview(&c.f.user, &c.f.owner, std::time::Duration::ZERO)
            .expect("hold"),
        terms: review.terms,
        consent: Consent::RemoteTextAndPersonalHoldV1,
    };
    let (code, submitted) = call(c, order, "submit", key, &json!(approval)).await;
    assert_eq!(code, 200, "{submitted}");
    c.f.job = submitted["job_id"].as_str().expect("job").into();
    r
}

#[tokio::test]
async fn only_current_personal_grant_can_read_approved_commit() {
    let mut c = setup_priced("client-aa").await;
    let pool = c.f.d.store.pool().clone();
    sqlx::query("UPDATE nodes SET region_id='jp' WHERE node_id=$1")
        .bind(&c.f.d.node)
        .execute(&pool)
        .await
        .expect("region");
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (mut connection, mut node, mut journal) = idle(&c, &gateway).await;
    let (_, order) = grant(&c, "text:order", "ot1", &c.f.user, false).await;
    let (id, result) = grant(&c, "text:result", "oy1", &c.f.user, false).await;
    let (_, expired) = grant(&c, "text:result", "oy1", &c.f.user, true).await;
    let (_, metadata) = grant(&c, "jobs:read", "oj1", &c.f.user, false).await;
    assert_eq!(
        call(&c, &result, "budgets", None, &Value::Null).await.0,
        401
    );
    let r = place(&mut c, &order).await;
    let path = format!(
        "/api/v1/automation/text-result/orders/{}/jobs/{}",
        r.invocation_id, c.f.job
    );
    assert_eq!(fetch(&c, &result, &path, false).await.0, 404);
    let response = candidate();
    let h = execute_header(&c, &mut connection, &mut node, &mut journal, &response).await;
    let mut raw = gateway.client(Some(&c.f.d.certificate)).await.expect("TLS");
    let receipt = raw
        .commit_output(tokio_stream::iter(output_frames(&h, &response)))
        .await
        .expect("commit")
        .into_inner();
    let (code, body) = fetch(&c, &result, &path, false).await;
    assert_eq!(code, 200, "{body}");
    let output: orange_protocol::personal_result::PersonalTextResult =
        serde_json::from_value(body.clone()).expect("only allowed fields");
    assert!(output.matches(&c.f.user, &c.f.owner, &r.invocation_id, &c.f.job));
    assert_eq!(output.text, "Hello");
    assert_eq!(output.commit_id, receipt.commit_id);
    assert_eq!(fetch(&c, &result, &path, false).await, (200, body));
    for token in [&order, &metadata, &expired] {
        assert_eq!(fetch(&c, token, &path, false).await.0, 401);
    }
    assert_eq!(fetch(&c, &result, &path, true).await.0, 401);
    for wrong in [&r.invocation_id, &c.f.job] {
        assert_eq!(
            fetch(&c, &result, &path.replace(wrong, "unknown"), false)
                .await
                .0,
            404
        );
    }
    assert_eq!(
        fetch(&c, &result, &format!("{path}?owner_id=other"), false)
            .await
            .0,
        422
    );
    let other = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
        .bind(&other)
        .execute(&pool)
        .await
        .expect("other owner");
    sqlx::query(
        "INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES($1,'test',$1,$1)",
    )
    .bind(&other)
    .execute(&pool)
    .await
    .expect("other user");
    let (_, unrelated) = grant(&c, "text:result", "oy1", &other, false).await;
    assert_eq!(fetch(&c, &unrelated, &path, false).await.0, 404);
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(&id)
        .execute(&pool)
        .await
        .expect("revoke");
    assert_eq!(fetch(&c, &result, &path, false).await.0, 401);
    let (_, fresh) = grant(&c, "text:result", "oy1", &c.f.user, false).await;
    assert_eq!(fetch(&c, &fresh, &path, false).await.0, 200);
    let source:String=sqlx::query_scalar("SELECT u.upload_id FROM result_source_bindings b JOIN artifact_uploads u USING(artifact_id) WHERE b.job_id=$1 AND u.owner_id=$2")
        .bind(&c.f.job).bind(&c.f.owner).fetch_one(&pool).await.expect("bound source");
    c.f.objects
        .delete(&c.f.actor, &c.f.owner, &source)
        .await
        .expect("delete approved input");
    assert_eq!(fetch(&c, &fresh, &path, false).await.0, 403);
    let (_, after_delete) = grant(&c, "text:result", "oy1", &c.f.user, false).await;
    assert_eq!(fetch(&c, &after_delete, &path, false).await.0, 403);
    sqlx::query("UPDATE user_sessions SET revoked=true WHERE user_id=$1")
        .bind(&c.f.user)
        .execute(&pool)
        .await
        .expect("session loss");
    assert_eq!(fetch(&c, &fresh, &path, false).await.0, 401);
    let commits: i64 =
        sqlx::query_scalar("SELECT count(*) FROM job_response_commits WHERE job_id=$1")
            .bind(&c.f.job)
            .fetch_one(&pool)
            .await
            .expect("commits");
    assert_eq!(commits, 1);
    connection.close();
    drop(raw);
    gateway.stop().await;
    c.meter.shutdown().await.expect("close meter");
    println!(
        "personal_result: commit=1 exact_text=true pending=hidden wrong_user=hidden metadata=denied order=denied expired=denied revoked=denied session_loss=denied deleted_source=denied reauth_after_delete=denied"
    );
}
