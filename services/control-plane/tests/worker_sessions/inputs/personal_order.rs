use super::*;
use orange_protocol::personal_order::{Approval, Consent, Prepare, Review, UploadConsent};
use orange_protocol::pricing::TextPlacement;
use serde_json::{Value, json};

pub(super) async fn call(
    c: &Case,
    token: &str,
    route: &str,
    key: Option<&str>,
    input: &Value,
) -> (u16, Value) {
    let app =
        orange_control_plane::artifacts::http::router(c.f.identity.clone(), c.f.objects.clone());
    let mut b = axum::http::Request::builder()
        .uri(format!("/api/v1/automation/text-order/{route}"))
        .header("authorization", format!("Bearer {token}"))
        .header("content-type", "application/json");
    if let Some(k) = key {
        b = b.method("POST").header("idempotency-key", k);
    }
    let req = b
        .body(axum::body::Body::from(
            serde_json::to_vec(input).expect("serialize test input"),
        ))
        .expect("build order request");
    let res = app.oneshot(req).await.expect("route order");
    assert_eq!(res.headers()["cache-control"], "no-store");
    let code = res.status().as_u16();
    let bytes = axum::body::to_bytes(res.into_body(), 131072)
        .await
        .expect("read bounded response");
    (code, serde_json::from_slice(&bytes).expect("private JSON"))
}

#[tokio::test]
async fn review_requires_exact_funding_and_atomic_input() {
    let c = setup_priced("client-aa").await;
    let pool = c.f.d.store.pool();
    sqlx::query("UPDATE nodes SET region_id='jp' WHERE node_id=$1")
        .bind(&c.f.d.node)
        .execute(pool)
        .await
        .expect("register node region");
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (connection, _node, _journal) = idle(&c, &gateway).await;
    let id = Uuid::new_v4().to_string();
    let token = format!("ot1.{id}.{}", "c".repeat(64));
    let verifier = hash_secret(&token);
    sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
        SELECT $1::text::uuid,session_id,user_id,$2,$3,floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,'text:order'
        FROM user_sessions WHERE user_id=$4").bind(&id).bind(&c.f.owner).bind(&verifier).bind(&c.f.user).execute(pool).await.expect("issue personal pairing fixture");
    sqlx::query("INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
        SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-180,expires_unix+400,desktop_scope FROM personal_job_pairings
        WHERE pairing_id=$1::text::uuid").bind(&id).execute(pool).await.expect("issue order grant fixture");
    for legacy in ["oj1.", "oh1.", "ow1.", "oi1.", "oc1.", "os1."] {
        assert_eq!(
            call(
                &c,
                &token.replace("ot1.", legacy),
                "budgets",
                None,
                &Value::Null
            )
            .await
            .0,
            401
        );
    }
    let (code, budgets) = call(&c, &token, "budgets", None, &Value::Null).await;
    assert_eq!(code, 200, "{budgets}");
    assert_eq!(budgets["owner_id"], c.f.owner);
    let (code,offers)=call(&c,&token,&format!("capacity?region_id=jp&model_version={}&estimated_input_units=11&output_limit=32&max_amount=990",c.f.request.model_version),None,&Value::Null).await;
    assert_eq!(code, 200, "{offers}");
    assert_eq!(offers["candidates"][0]["price"]["price_version"], c.price);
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
            max_amount: "990".to_owned().try_into().expect("parse ceiling"),
        },
        consent: UploadConsent::UploadSingleMessageForQuoteV1,
    };
    let key = Some(r.invocation_id.as_str());
    let body = serde_json::to_value(&r).expect("serialize preparation");
    let mut bad = body.clone();
    bad["owner_id"] = json!(c.f.d.owner);
    assert_eq!(call(&c, &token, "review", key, &bad).await.0, 403);
    bad = body.clone();
    bad.as_object_mut()
        .expect("prepare object")
        .remove("consent");
    assert_eq!(call(&c, &token, "review", key, &bad).await.0, 422);
    let (code, view) = call(&c, &token, "review", key, &body).await;
    assert_eq!(code, 200, "{view}");
    let review: Review = serde_json::from_value(view).expect("parse review");
    r.matches(&review.terms).expect("validate input binding");
    let hold = review
        .preview(&c.f.user, &c.f.owner, std::time::Duration::ZERO)
        .expect("preview gift hold");
    let maximum = review.terms.quote.max_amount.0.units();
    assert!(maximum > 0 && maximum <= 990);
    let approval = Approval {
        terms: review.terms,
        hold,
        consent: Consent::RemoteTextAndPersonalHoldV1,
    };
    let receipt = format!("orders/{}", r.invocation_id);
    assert_eq!(call(&c, &token, &receipt, None, &Value::Null).await.0, 404);
    let mut submit = serde_json::to_value(&approval).expect("serialize approval");
    submit["terms"]["placement"]["region_id"] = json!("us");
    assert_eq!(call(&c, &token, "submit", key, &submit).await.0, 409);
    submit = serde_json::to_value(&approval).expect("restore original approval");
    sqlx::query("UPDATE wallets SET gift=0 WHERE owner_id=$1")
        .bind(&c.f.owner)
        .execute(pool)
        .await
        .expect("deplete funds");
    let (code, insufficient) = call(&c, &token, "submit", key, &submit).await;
    assert_eq!(code, 409, "{insufficient}");
    assert!(
        insufficient.to_string().contains("INSUFFICIENT_FUNDS"),
        "{insufficient}"
    );
    sqlx::query("UPDATE wallets SET gift=0,purchased=1000 WHERE owner_id=$1")
        .bind(&c.f.owner)
        .execute(pool)
        .await
        .expect("change funding source");
    let (code, conflict) = call(&c, &token, "submit", key, &submit).await;
    assert_eq!(code, 409, "{conflict}");
    assert!(
        conflict.to_string().contains("FUNDING_CHANGED"),
        "{conflict}"
    );
    // Even guessing the new split cannot replace a fresh server preview.
    let mut guessed = submit.clone();
    guessed["hold"] = json!({"gift":"0","earned":"0","purchased":maximum.to_string()});
    let (code, changed) = call(&c, &token, "submit", key, &guessed).await;
    assert_eq!(code, 409, "{changed}");
    assert!(changed.to_string().contains("FUNDING_CHANGED"));
    let pending: (i64, i64, i64) = sqlx::query_as(
        "SELECT b.reserved,w.reserved_purchased,(SELECT count(*) FROM jobs WHERE invocation_id=$2)
        FROM budget_roots b JOIN wallets w USING(owner_id) WHERE root_budget_id=$1",
    )
    .bind(&c.budget)
    .bind(&r.invocation_id)
    .fetch_one(pool)
    .await
    .expect("check no effects");
    assert_eq!(pending, (0, 0, 0));
    let (code, updated) = call(&c, &token, "review", key, &body).await;
    assert_eq!(code, 200, "{updated}");
    let refreshed: Review = serde_json::from_value(updated).expect("parse refreshed review");
    assert_eq!(
        refreshed.terms.quote.quote_id,
        approval.terms.quote.quote_id
    );
    let next = Approval {
        hold: refreshed
            .preview(&c.f.user, &c.f.owner, std::time::Duration::ZERO)
            .expect("preview purchased hold"),
        ..approval
    };
    let current = serde_json::to_value(&next).expect("serialize refreshed approval");
    assert_eq!(current, guessed);
    let ((a, first), (b, second)) = tokio::join!(
        call(&c, &token, "submit", key, &current),
        call(&c, &token, "submit", key, &current)
    );
    assert_eq!((a, b), (200, 200), "{first} {second}");
    assert_eq!(first, second);
    assert_eq!(
        call(&c, &token, &receipt, None, &Value::Null).await,
        (200, first.clone())
    );
    assert_eq!(call(&c, &token, "submit", key, &submit).await.0, 409);
    let facts:(i64,i64,i64,i64,i64)=sqlx::query_as("SELECT b.reserved,w.reserved_purchased,
        (SELECT count(*) FROM jobs WHERE invocation_id=$2),
        (SELECT count(*) FROM job_inputs i JOIN jobs j USING(job_id) WHERE j.invocation_id=$2 AND i.artifact_sha256=$3),
        (SELECT count(*) FROM personal_text_approvals a JOIN jobs j USING(job_id) WHERE j.invocation_id=$2)
        FROM budget_roots b JOIN wallets w USING(owner_id) WHERE root_budget_id=$1")
        .bind(&c.budget).bind(&r.invocation_id).bind(&next.terms.input_sha256).fetch_one(pool).await.expect("inspect single reservation");
    assert_eq!(facts, (maximum, maximum, 1, 1, 1));
    // A second unsubmitted quote must expire, while the accepted one remains recoverable.
    let mut fresh = body.clone();
    let second_id = Uuid::new_v4().to_string();
    fresh["invocation_id"] = json!(second_id);
    let (code, value) = call(&c, &token, "review", Some(&second_id), &fresh).await;
    assert_eq!(code, 200, "{value}");
    let last: Review = serde_json::from_value(value).expect("parse second review");
    let last_order = Approval {
        hold: last
            .preview(&c.f.user, &c.f.owner, std::time::Duration::ZERO)
            .expect("preview second hold"),
        terms: last.terms,
        consent: Consent::RemoteTextAndPersonalHoldV1,
    };
    connection.close();
    sqlx::query("SELECT pg_sleep_until(expires_at+interval '10 milliseconds') FROM quotes WHERE quote_id=$1")
        .bind(&last_order.terms.quote.quote_id).execute(pool).await.expect("wait for database deadline");
    let (code, expired) = call(&c, &token, "submit", Some(&second_id), &json!(last_order)).await;
    assert_eq!(code, 409, "{expired}");
    assert!(expired.to_string().contains("QUOTE_EXPIRED"), "{expired}");
    assert_eq!(
        call(&c, &token, "submit", key, &current).await,
        (200, first)
    );
    let totals:(i64,i64,i64)=sqlx::query_as("SELECT w.reserved_purchased,b.reserved,(SELECT count(*) FROM jobs WHERE invocation_id=$2) FROM wallets w JOIN budget_roots b USING(owner_id) WHERE b.root_budget_id=$1")
        .bind(&c.budget).bind(&second_id).fetch_one(pool).await.expect("inspect expired order");
    assert_eq!(totals, (maximum, maximum, 0));
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(&id)
        .execute(pool)
        .await
        .expect("revoke grant");
    assert_eq!(call(&c, &token, "submit", key, &current).await.0, 401);
    assert_eq!(call(&c, &token, &receipt, None, &Value::Null).await.0, 401);
    println!(
        "personal_order: held={maximum} jobs=1 bound_inputs=1 approvals=1 readonly_recovery=true changed_source_effects=0 unreviewed_split=denied expired_new=denied expired_replay=original revoked_replay=denied"
    );
    gateway.stop().await;
    c.meter.shutdown().await.expect("stop meter");
    c.f.objects.drain().await.expect("drain objects");
}
