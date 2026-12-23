#[path = "personal_dialogue.rs"]
mod dialogue;
#[path = "first_order.rs"]
mod first_order;
#[path = "gpu.rs"]
mod gpu;
#[path = "last_slot.rs"]
mod last_slot;
#[path = "rate_bands.rs"]
mod rate_bands;
#[path = "regions.rs"]
mod regions;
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
    let uri = if route.starts_with("offers/") {
        format!("/network/v1/{route}")
    } else {
        format!("/api/v1/automation/text-order/{route}")
    };
    let mut b = axum::http::Request::builder()
        .uri(uri)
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
    let (c, gateway, connection, _node, _journal, token, id) = trial_fixture().await;
    let pool = c.f.d.store.pool();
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
    let r = preparation(&c);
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

async fn trial_fixture() -> (
    Case,
    Running,
    ControlConnection,
    NodeJournal,
    ExecutionJournal,
    String,
    String,
) {
    let c = setup_priced("client-aa").await;
    let pool = c.f.d.store.pool();
    sqlx::query("UPDATE nodes SET region_id='jp' WHERE node_id=$1")
        .bind(&c.f.d.node)
        .execute(pool)
        .await
        .expect("register node region");
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let root = PathBuf::from(std::env::var("ORANGE_WORKER_TLS_DIR").expect("root"));
    let mut _node = NodeJournal::open(
        &root.join(format!("node-{}.sqlite", Uuid::new_v4())),
        c.f.d.node.clone(),
    )
    .expect("node");
    let mut _journal = ExecutionJournal::open(
        &root.join(format!("execution-{}.sqlite", Uuid::new_v4())),
        c.f.d.node.clone(),
    )
    .expect("journal");
    let connection = ControlConnection::connect_managed_cpu(
        worker_config(&gateway, &c.f.d),
        &mut _node,
        &mut _journal,
        true,
    )
    .await
    .expect("managed personal session");
    let id = Uuid::new_v4().to_string();
    let token = format!("ot1.{id}.{}", "c".repeat(64));
    let verifier = hash_secret(&token);
    sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
        SELECT $1::text::uuid,session_id,user_id,$2,$3,floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,'text:order'
        FROM user_sessions WHERE user_id=$4").bind(&id).bind(&c.f.owner).bind(&verifier).bind(&c.f.user).execute(pool).await.expect("issue personal pairing fixture");
    sqlx::query("INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
        SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-180,expires_unix+400,desktop_scope FROM personal_job_pairings
        WHERE pairing_id=$1::text::uuid").bind(&id).execute(pool).await.expect("issue order grant fixture");
    (c, gateway, connection, _node, _journal, token, id)
}
fn preparation(c: &Case) -> Prepare {
    Prepare {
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
    }
}

// The fixture invokes a separate PostgreSQL client synchronously. Keep
// gateway transactions progressing while that client waits for row locks.
fn operator(args: &[&str]) -> Value {
    let script = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../server/distribution/personal/trial.py");
    let output =
        std::process::Command::new(std::env::var_os("ORANGE_TEST_PYTHON").expect("Python"))
            .arg("-I")
            .arg(script)
            .arg("--database-url-file")
            .arg(std::env::var_os("ORANGE_TRIAL_DATABASE_FILE").expect("isolated URL file"))
            .args(args)
            .output()
            .expect("run private trial helper");
    assert!(
        output.status.success(),
        "trial action {}: {}",
        args[0],
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("operator response")
}
fn invite(c: &Case, quota: i64) -> String {
    let r = operator(&[
        "invite",
        "--buyer",
        &c.f.owner,
        "--node",
        &c.f.d.node,
        "--max-credits",
        &quota.to_string(),
        "--max-jobs",
        "1",
        "--hours",
        "2",
    ]);
    assert_eq!(r["provider"], c.f.d.owner);
    r["invite_id"].as_str().expect("invitation").to_owned()
}
async fn reviewed(c: &Case, token: &str, r: &Prepare) -> Approval {
    let (code, data) = call(c, token, "review", Some(&r.invocation_id), &json!(r)).await;
    assert_eq!(code, 200, "{data}");
    let review: Review = serde_json::from_value(data).expect("trial review");
    r.matches(&review.terms).expect("review terms");
    Approval {
        hold: review
            .preview(&c.f.user, &c.f.owner, std::time::Duration::ZERO)
            .expect("funding"),
        terms: review.terms,
        consent: Consent::RemoteTextAndPersonalHoldV1,
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn invited_only_reservations_and_recovery() {
    let (c, gateway, connection, node, journal, token, _id) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    assert_eq!(operator(&["start", "--days", "14"])["paused"], false);
    let r = preparation(&c);
    let capacity = format!(
        "capacity?region_id=jp&model_version={}&estimated_input_units=11&output_limit=32&max_amount=990",
        r.placement.model_version
    );
    let count = || async {
        sqlx::query_scalar::<_, i64>("SELECT count(*) FROM artifacts")
            .fetch_one(pool)
            .await
            .expect("objects")
    };
    let before = count().await;
    assert_eq!(
        call(&c, &token, "review", Some(&r.invocation_id), &json!(r))
            .await
            .0,
        403
    );
    assert_eq!(count().await, before);
    assert_eq!(
        call(&c, &token, &capacity, None, &Value::Null).await.1["candidates"],
        json!([])
    );
    let empty = call(&c, &token, "sharing", None, &Value::Null).await;
    assert_eq!(empty.0, 200);
    assert_eq!(empty.1["routes"], json!([]));
    let first = invite(&c, 1000);
    let view = call(&c, &token, "sharing", None, &Value::Null).await;
    assert_eq!(view.1["mode"], "invited");
    assert_eq!(view.1["routes"][0]["jobs_left"], 1);
    assert_eq!(
        view.1["routes"][0]["node_id"],
        orange_protocol::request_digest("personal-legacy-device-v1", &(&c.f.owner, &c.f.d.node))
            .expect("audience alias")
    );
    assert!(!view.1.to_string().contains(&c.f.d.node));
    assert!(!view.1.to_string().contains(&c.f.d.owner));
    let approval = reviewed(&c, &token, &r).await;
    let key = Some(r.invocation_id.as_str());
    assert_eq!(operator(&["pause"])["paused"], true);
    assert_eq!(
        call(&c, &token, "submit", key, &json!(approval)).await.0,
        409
    );
    assert_eq!(operator(&["resume"])["paused"], false);
    assert_eq!(operator(&["withdraw", &first])["invite_id"], first);
    assert_eq!(operator(&["withdraw", &first])["invite_id"], first);
    let second = invite(&c, 1000);
    assert_eq!(
        call(&c, &token, "submit", key, &json!(approval)).await.0,
        409,
        "new invitation cannot revive old quote"
    );
    let stats = || async {
        sqlx::query_as::<_,(i64,i64,i32,i64,i64)>("SELECT w.reserved_gift,w.reserved_purchased,i.used_jobs,i.held,i.spent
        FROM wallets w JOIN personal_invites i ON i.buyer=w.owner_id WHERE i.invite_id=$1::text::uuid")
        .bind(&second).fetch_one(pool).await.expect("wallet and trial")
    };
    assert_eq!(stats().await, (0, 0, 0, 0, 0));
    let r = preparation(&c);
    let approved = reviewed(&c, &token, &r).await;
    let another = preparation(&c);
    let extra = reviewed(&c, &token, &another).await;
    let maximum = approved.terms.quote.max_amount.0.units();
    assert!(maximum > 0);
    let data = json!(approved);
    let key = Some(r.invocation_id.as_str());
    let (a, b) = tokio::join!(
        call(&c, &token, "submit", key, &data),
        call(&c, &token, "submit", key, &data)
    );
    assert_eq!(a.0, 200, "{}", a.1);
    assert_eq!(a, b);
    assert_eq!(stats().await, (maximum, 0, 1, maximum, 0));
    let view = call(&c, &token, "sharing", None, &Value::Null).await;
    assert_eq!(view.1["routes"][0]["jobs_left"], 0);
    assert_eq!(view.1["routes"][0]["eligible"], false);
    assert_eq!(view.1["routes"][0]["held"], maximum.to_string());
    assert_eq!(
        call(
            &c,
            &token,
            "submit",
            Some(&another.invocation_id),
            &json!(extra)
        )
        .await
        .0,
        409
    );
    assert_eq!(
        call(&c, &token, &capacity, None, &Value::Null).await.1["candidates"],
        json!([])
    );
    let job = sqlx::query_scalar::<_, String>(
        "SELECT job_id FROM personal_trial_holds WHERE invite_id=$1::text::uuid",
    )
    .bind(&second)
    .fetch_one(pool)
    .await
    .expect("trial reservation");
    let can_dispatch = || async {
        sqlx::query_scalar::<_, bool>("SELECT personal_trial_dispatch($1,$2)")
            .bind(&job)
            .bind(&c.f.d.node)
            .fetch_one(pool)
            .await
            .expect("gate")
    };
    assert!(can_dispatch().await);
    sqlx::query(
        "UPDATE personal_invites SET revoked_at=clock_timestamp() WHERE invite_id=$1::text::uuid",
    )
    .bind(&second)
    .execute(pool)
    .await
    .expect("withdraw before dispatch");
    assert!(!can_dispatch().await);
    assert_eq!(
        call(
            &c,
            &token,
            &format!("orders/{}", r.invocation_id),
            None,
            &Value::Null
        )
        .await,
        a
    );
    for _ in 0..2 {
        c.f.d
            .store
            .cancel_queued(&c.f.owner, &job, "trial-cleanup")
            .await
            .expect("release");
    }
    assert_eq!(stats().await, (0, 0, 1, 0, 0));
    println!(
        "personal_trial uninvited_uploads=0 pause_denied=true old_quote_denied=true holds=1 quota_denied=true revoked_dispatch=false released=1"
    );
    let empty = call(&c, &token, "sharing", None, &Value::Null).await;
    assert_eq!(empty.1["routes"], json!([]));
    let third = invite(&c, 1000);
    let mut real = preparation(&c);
    real.prompt = "Reply only with the word orange.".into();
    let confirmed = reviewed(&c, &token, &real).await;
    let submit = json!(confirmed);
    let submitted = call(&c, &token, "submit", Some(&real.invocation_id), &submit).await;
    assert_eq!(submitted.0, 200, "{}", submitted.1);
    let job: String = sqlx::query_scalar(
        "SELECT job_id FROM personal_trial_holds WHERE invite_id=$1::text::uuid",
    )
    .bind(&third)
    .fetch_one(pool)
    .await
    .expect("new invited task");
    let live_connection = execute_trial(&c, connection, node, journal).await;
    let row:(i64,i64,i64,i64,i64,i64,i64)=sqlx::query_as("SELECT j.charge,w.gift,w.reserved_gift,i.spent,i.held,v.pending_earned,
        (SELECT count(*) FROM ledger_transactions WHERE business_key='settle:'||j.job_id)
        FROM jobs j JOIN personal_trial_holds h USING(job_id) JOIN personal_invites i USING(invite_id)
        JOIN wallets w ON w.owner_id=i.buyer JOIN wallets v ON v.owner_id=i.provider
        WHERE j.job_id=$1 AND j.settlement_state='settled' AND j.charge=h.charge")
        .bind(&job).fetch_one(pool).await.expect("single settlement and cap");
    let charge = row.0;
    assert!(charge > 0 && charge <= confirmed.terms.quote.max_amount.0.units());
    assert_eq!(
        row,
        (
            charge,
            1000 - charge,
            0,
            charge,
            0,
            charge - (charge * 2000 / 10000),
            1
        )
    );
    println!(
        "trial_delivery real_cpu=true original_receipt=true settled_once=true charge={charge} held=0 provider_pending={} tools=0",
        row.5
    );
    let final_status = operator(&["status"]);
    assert_eq!(final_status["invites"][0]["spent"], charge);
    assert_eq!(final_status["invites"][0]["held"], 0);
    let assessment = format!("assessment/{}", real.invocation_id);
    let bill = call(&c, &token, &assessment, None, &Value::Null).await;
    assert_eq!(bill.0, 200, "{}", bill.1);
    assert_eq!(bill.1["verified"], true, "{}", bill.1);
    assert_eq!(bill.1["evidence"]["charge"], charge.to_string());
    assert_eq!(bill.1["evidence"]["node_id"], confirmed.terms.node_id);
    assert!(!bill.1.to_string().contains(&c.f.d.node));
    assert_eq!(bill.1["review"], Value::Null);
    let key = Some(real.invocation_id.as_str());
    assert_eq!(operator(&["withdraw", &third])["invite_id"], third);
    let listing = operator(&[
        "list-node",
        "--provider",
        &c.f.d.owner,
        "--node",
        &c.f.d.node,
        "--max-credits",
        "900",
        "--hours",
        "1",
        "--max-jobs",
        "1",
    ]);
    let listing_id = listing["listing_id"].as_str().expect("listing id");
    let marketplace = call(&c, &token, "sharing", None, &Value::Null).await;
    assert_eq!(marketplace.1["mode"], "market", "{}", marketplace.1);
    assert_eq!(marketplace.1["routes"][0]["jobs_left"], 1);
    let candidate = call(&c, &token, &capacity, None, &Value::Null).await;
    assert_eq!(
        candidate.1["candidates"][0]["price"]["price_version"], c.price,
        "{}",
        candidate.1
    );
    let m = preparation(&c);
    let quote = reviewed(&c, &token, &m).await;
    let order = call(&c, &token, "submit", Some(&m.invocation_id), &json!(quote)).await;
    assert_eq!(order.0, 200, "{}", order.1);
    let status = operator(&["status"]);
    assert_eq!(status["listings"][0]["used_jobs"], 1);
    assert_eq!(
        status["listings"][0]["held"],
        quote.terms.quote.max_amount.0.units()
    );
    let market_job = order.1["job_id"].as_str().expect("market job");
    assert_eq!(operator(&["unlist", listing_id])["listing_id"], listing_id);
    let live: bool = sqlx::query_scalar("SELECT personal_trial_dispatch($1,$2)")
        .bind(market_job)
        .bind(&c.f.d.node)
        .fetch_one(pool)
        .await
        .expect("withdrawn");
    assert!(!live);
    c.f.d
        .store
        .cancel_queued(&c.f.owner, market_job, "market-cleanup")
        .await
        .expect("release market hold");
    assert_eq!(operator(&["status"])["listings"][0]["held"], 0);
    // Desktop startup must not extend the worker lease. Finish the live
    // capacity checks first, then review the original order after delisting.
    if let Ok(category) = std::env::var("ORANGE_TRIAL_DIALOGUE") {
        assert!(matches!(category.as_str(), "quality" | "delivery"));
        dialogue::exercise(&c, &token, &job, &real.invocation_id, &category).await;
    } else {
        let open = json!({"job_id":job,"action":"charge","confirmed":true});
        let mut wrong = open.clone();
        wrong["job_id"] = json!("someone-else");
        assert_eq!(call(&c, &token, &assessment, key, &wrong).await.0, 403);
        let mut rejected = open.clone();
        rejected["confirmed"] = json!(false);
        assert_eq!(call(&c, &token, &assessment, key, &rejected).await.0, 422);
        let (left, right) = tokio::join!(
            call(&c, &token, &assessment, key, &open),
            call(&c, &token, &assessment, key, &open)
        );
        assert_eq!(left.0, 200, "{}", left.1);
        assert_eq!(left, right);
        assert_eq!(left.1["review"]["status"], "verified");
        assert_eq!(
            call(&c, &token, &assessment, None, &Value::Null).await,
            left
        );
        let mut close = json!({"job_id":job,"action":"accepted","confirmed":true,"ticket":"wrong"});
        assert_eq!(call(&c, &token, &assessment, key, &close).await.0, 409);
        close["ticket"] = left.1["review"]["ticket"].clone();
        let ended = call(&c, &token, &assessment, key, &close).await;
        assert_eq!(ended.1["review"]["status"], "accepted", "{}", ended.1);
        assert_eq!(call(&c, &token, &assessment, key, &close).await, ended);
    }
    let posted: i64 =
        sqlx::query_scalar("SELECT count(*) FROM ledger_transactions WHERE business_key=$1")
            .bind(format!("settle:{job}"))
            .fetch_one(pool)
            .await
            .expect("one settlement");
    assert_eq!(posted, 1);
    println!(
        "local_market matched=true withdrawal_stopped_dispatch=true hold_released=true charge_verified=true review_deduplicated=true closed=true ledger_mutations_during_review=0"
    );
    let report = operator(&["report"]);
    assert_eq!(report["reconciled"], true);
    assert_eq!(report["test_credits"], charge.to_string());
    assert_eq!(report["provider_pending"], row.5.to_string());
    assert_eq!(report["delivered"], 1);
    assert_eq!(report["settled"], 3);
    assert_eq!(report["cancelled"], 2);
    assert_eq!(report["failed"], 0);
    assert_eq!(report["completion_ratio"], json!(0.3333));
    assert_eq!(report["pending"], 0);
    assert_eq!(report["open_reviews"], 0);
    assert_eq!(report["repeat_buyers"], 1);
    assert_eq!(report["actual_unit_cost"], Value::Null);
    println!("reconciliation {report}");
    live_connection.close();

    gateway.stop().await;
    c.meter.shutdown().await.expect("stop meter");
    c.f.objects.drain().await.expect("drain objects");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn personal_directory_visibility() {
    let (c, _gateway, _connection, _node, _journal, token, id) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    let query = |friends: bool, public: bool| {
        json!({
            "scope":{"friends":friends,"public":public},
            "model_version":c.f.request.model_version,"region":"jp","maximum":"990",
            "input_units":11,"output_limit":32,"preference":"balanced"
        })
    };
    let lookup = async |f: bool, p: bool| {
        let (code, view) = call(
            &c,
            &token,
            "offers/search",
            Some("read-directory"),
            &query(f, p),
        )
        .await;
        assert_eq!(code, 200, "{view}");
        let rows = view["candidates"].as_array().expect("candidates");
        for r in rows {
            assert!(
                r["offer_id"]
                    .as_str()
                    .is_some_and(orange_protocol::valid_digest)
            );
            assert!(
                r["valid_until"].as_i64().expect("deadline")
                    > view["observed_unix"].as_i64().expect("observed")
            );
            for hidden in [
                "provider",
                "node_id",
                "endpoint",
                "source_id",
                "buyer",
                "price_version",
                "peer",
            ] {
                assert!(r.get(hidden).is_none());
            }
        }
        rows.iter()
            .map(|r| r["source"].as_str().expect("source").to_owned())
            .collect::<Vec<_>>()
    };
    let counts = || async {
        sqlx::query_as::<_,(i64,i64,i64,i64,i64)>("SELECT (SELECT count(*) FROM artifacts),(SELECT count(*) FROM jobs),
         (SELECT count(*) FROM quotes),(SELECT count(*) FROM ledger_transactions),(SELECT count(*) FROM personal_trial_holds)")
        .fetch_one(pool).await.expect("count side effects")
    };
    let before = counts().await;
    assert!(lookup(true, true).await.is_empty());
    operator(&["start", "--days", "14"]);
    assert!(lookup(true, true).await.is_empty());
    let grant = invite(&c, 1000);
    assert_eq!(lookup(true, true).await, ["friend_grant"]);
    assert!(lookup(false, true).await.is_empty());
    let offer = operator(&[
        "list-node",
        "--provider",
        &c.f.d.owner,
        "--node",
        &c.f.d.node,
        "--max-credits",
        "900",
        "--hours",
        "1",
        "--max-jobs",
        "5",
    ]);
    assert_eq!(lookup(true, true).await, ["friend_grant", "public_listing"]);
    assert_eq!(lookup(false, true).await, ["public_listing"]);
    assert_eq!(lookup(true, false).await, ["friend_grant"]);
    assert!(lookup(false, false).await.is_empty());
    operator(&["pause"]);
    assert!(lookup(true, true).await.is_empty());
    operator(&["resume"]);
    operator(&["withdraw", &grant]);
    assert_eq!(lookup(true, true).await, ["public_listing"]);
    assert!(lookup(true, false).await.is_empty());
    let _replacement = invite(&c, 1000);
    operator(&["unlist", offer["listing_id"].as_str().expect("listing")]);
    assert_eq!(lookup(true, true).await, ["friend_grant"]);
    let mut invalid = query(true, true);
    invalid["prompt"] = "must not be accepted".into();
    let (code, reason) = call(&c, &token, "offers/search", Some("invalid"), &invalid).await;
    assert_eq!(code, 422);
    assert_eq!(reason["code"], "VALIDATION_ERROR");
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(id)
        .execute(pool)
        .await
        .expect("revoke");
    let code = call(
        &c,
        &token,
        "offers/search",
        Some("revoked"),
        &query(true, true),
    )
    .await
    .0;
    assert!([401, 403].contains(&code), "{code}");
    assert_eq!(counts().await, before);
    println!("PERSONAL_DIRECTORY scopes=4 independent=true replayAfterRevoke=false side_effects=0");
}

async fn execute_trial(
    c: &Case,
    connection: ControlConnection,
    node: NodeJournal,
    journal: ExecutionJournal,
) -> ControlConnection {
    let (broker, supervisor) = broker(&c.f).await;
    run_delivery(
        c,
        CpuResources {
            connection,
            node_journal: node,
            journal,
            broker,
            supervisor,
        },
        &runtime(),
    )
    .await
    .connection
}
async fn run_delivery(
    c: &Case,
    mut worker_state: CpuResources,
    engine: &tempfile::TempDir,
) -> CpuResources {
    let assigned = tokio::time::timeout(Duration::from_secs(12), async {
        loop {
            let poll = worker_state
                .connection
                .poll_execution(
                    "priced-test",
                    &mut worker_state.node_journal,
                    &mut worker_state.journal,
                )
                .await
                .expect("poll approved task");
            if let Some(assignment) = poll.assignment {
                break assignment;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("invited worker dispatch");
    let mut worker = spawn_cpu(
        worker_state,
        CpuExecutionSpec {
            command_id: assigned.command_id.clone(),
            profile_id: c.f.profile.clone(),
            profile: profile(),
            runtime_directory: engine.path().to_path_buf(),
            capability_snapshot: "priced-test".into(),
        },
    );
    let mut exit = tokio::time::timeout(Duration::from_secs(110), worker.wait())
        .await
        .expect("bounded real inference")
        .expect("owner");
    assert!(exit.report.cleanup_confirmed, "{}", exit.report.outcome);
    let candidate = exit.report.response.expect("real answer required");
    assert!(candidate.text.to_lowercase().contains("orange"));
    assert!(candidate.tool_calls.is_empty());
    let result = exit
        .resources
        .connection
        .commit_output(
            &mut exit.resources.journal,
            &assigned.command_id,
            &candidate,
        )
        .await
        .expect("commit output");
    let recovery = exit
        .resources
        .connection
        .query_output(&mut exit.resources.journal, &assigned.command_id)
        .await
        .expect("recover original receipt");
    assert_eq!(result, recovery);
    exit.resources
        .connection
        .confirm_cpu_cleanup(&mut exit.resources.journal, &assigned.command_id)
        .await
        .expect("confirmed CPU cleanup before next offer");
    for _ in 0..2 {
        assert_eq!(
            c.f.objects.settle_ready(50).await.expect("recheck settled"),
            (0, 0)
        );
    }
    exit.resources
}
async fn regional(c: &Case, token: &str, spec: &Value, extra: &[&str]) -> Value {
    let body = json!({"search":spec,"additional_regions":extra,"model_sha256":c.f.model_sha});
    let (code, matched) = call(c, token, "offers/match", Some("regional"), &body).await;
    assert_eq!(code, 200, "{matched}");
    for hidden in [&c.f.d.node, &c.f.d.owner, &c.price] {
        assert!(
            !matched.to_string().contains(hidden),
            "directory disclosed internal identity"
        );
    }
    let page: orange_protocol::personal_sharing::Directory =
        serde_json::from_value(matched["directory"].clone()).expect("matches");
    let model: orange_protocol::pricing::ReviewedTextModel =
        serde_json::from_value(matched["model"].clone()).expect("model");
    assert_eq!(page.candidates.len(), model.offers.len());
    for (candidate, rate) in page.candidates.iter().zip(model.offers) {
        assert!(candidate.matches_rate(&rate));
        assert_eq!(candidate.selection().alias(), rate.node_id);
    }
    matched
}
async fn selected(c: &Case, token: &str, public: bool) -> (String, Value) {
    let r = preparation(c);
    let spec = json!({"scope":{"friends":true,"public":true},"model_version":c.f.request.model_version,
        "region":"jp","maximum":"990","input_units":11,"output_limit":32,"preference":"balanced"});
    let matched = regional(c, token, &spec, &[]).await;
    let d = &matched["directory"];
    let source = if public {
        "public_listing"
    } else {
        "friend_grant"
    };
    let candidate = d["candidates"]
        .as_array()
        .expect("candidate array")
        .iter()
        .find(|v| v["source"] == source)
        .expect("expected scope available");
    let view: orange_protocol::personal_sharing::Candidate =
        serde_json::from_value(candidate.clone()).expect("selected candidate");
    let model: orange_protocol::pricing::ReviewedTextModel =
        serde_json::from_value(matched["model"].clone()).expect("matched model");
    assert_eq!(
        model.offers.iter().filter(|r| view.matches_rate(r)).count(),
        1
    );
    let selection = json!({"offer_id":candidate["offer_id"],"provider_alias":candidate["provider_alias"],"source":source,"valid_until":candidate["valid_until"]});
    let input = json!({"selection":selection,"search":spec,"user_id":r.user_id,"owner_id":r.owner_id,
        "invocation_id":r.invocation_id,"root_budget_id":r.root_budget_id,
        "prompt":"Reply only with the word orange.","consent":r.consent});
    (r.invocation_id, input)
}
async fn approve_selection(c: &Case, token: &str, key: &str, input: &Value) -> Value {
    let (code, data) = call(c, token, "offers/review", Some(key), input).await;
    assert_eq!(code, 200, "{data}");
    assert_eq!(data["terms"]["selection"], input["selection"]);
    assert_ne!(data["terms"]["node_id"], c.f.d.node);
    let review: Review = serde_json::from_value(data).expect("approved review");
    json!(Approval {
        hold: review
            .preview(&c.f.user, &c.f.owner, Duration::ZERO)
            .expect("source allocation"),
        terms: review.terms,
        consent: Consent::RemoteTextAndPersonalHoldV1
    })
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn selected_order() {
    let (c, gateway, connection, node, journal, token, _id) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    assert_eq!(
        operator(&["start", "--sandbox-funds"])["sandbox_funds"],
        true
    );
    let grant = invite(&c, 1000);
    let list = || {
        operator(&[
            "list-node",
            "--provider",
            &c.f.d.owner,
            "--node",
            &c.f.d.node,
            "--max-credits",
            "1000",
            "--hours",
            "1",
            "--max-jobs",
            "2",
        ])["listing_id"]
            .as_str()
            .expect("listing id")
            .to_owned()
    };
    let first = list();
    let artifacts = || async {
        sqlx::query_scalar::<_, i64>("SELECT count(*) FROM artifacts")
            .fetch_one(pool)
            .await
            .expect("artifact count")
    };
    let before = artifacts().await;
    let (key, req) = selected(&c, &token, true).await;
    let mut forged = req.clone();
    forged["selection"]["source"] = "friend_grant".into();
    assert_ne!(
        call(&c, &token, "offers/review", Some(&key), &forged)
            .await
            .0,
        200
    );
    operator(&["pause"]);
    operator(&["resume"]);
    assert_ne!(
        call(&c, &token, "offers/review", Some(&key), &req).await.0,
        200
    );
    assert_eq!(before, artifacts().await);
    // Test fixtures below seed balances, not a payment or a checkout certification.
    sqlx::query("UPDATE wallets SET gift=1,earned=1,purchased=1000 WHERE owner_id=$1")
        .bind(&c.f.owner)
        .execute(pool)
        .await
        .expect("test balances");
    let (key, req) = selected(&c, &token, true).await;
    let old = approve_selection(&c, &token, &key, &req).await;
    let (friend, req) = selected(&c, &token, false).await;
    let approved = approve_selection(&c, &token, &friend, &req).await;
    operator(&["unlist", &first]);
    let second = list();
    assert_eq!(call(&c, &token, "submit", Some(&key), &old).await.0, 409);
    let (key, req) = selected(&c, &token, true).await;
    let alternate = approve_selection(&c, &token, &key, &req).await;
    let mut forged = approved.clone();
    forged["terms"]["selection"]["source"] = "public_listing".into();
    assert_ne!(
        call(&c, &token, "submit", Some(&friend), &forged).await.0,
        200
    );
    let submit = call(&c, &token, "submit", Some(&friend), &approved).await;
    assert_eq!(submit.0, 200, "{}", submit.1);
    let denied = call(&c, &token, "submit", Some(&key), &alternate).await;
    assert_eq!(denied.0, 409, "{}", denied.1);
    let (job,): (String,) =
        sqlx::query_as("SELECT job_id FROM personal_trial_holds WHERE invite_id=$1::text::uuid")
            .bind(&grant)
            .fetch_one(pool)
            .await
            .expect("friend hold");
    let ready = || async {
        sqlx::query_scalar::<_, bool>("SELECT personal_trial_dispatch($1,$2)")
            .bind(&job)
            .bind(&c.f.d.node)
            .fetch_one(pool)
            .await
            .expect("dispatch permission")
    };
    assert!(ready().await);
    operator(&["withdraw", &grant]);
    assert!(!ready().await);
    c.f.d
        .store
        .cancel_queued(&c.f.owner, &job, "selection-cancel")
        .await
        .expect("cancel queued friend job");
    let stats = || async {
        sqlx::query_as::<_,(i64,i64,i64,i64,i64,i64)>("SELECT gift,earned,purchased,reserved_gift,reserved_earned,reserved_purchased FROM wallets WHERE owner_id=$1").bind(&c.f.owner).fetch_one(pool).await.expect("wallet balances")
    };
    assert_eq!(stats().await, (1, 1, 1000, 0, 0, 0));
    let _replacement = invite(&c, 1000);
    let (key, req) = selected(&c, &token, true).await;
    let payment = approve_selection(&c, &token, &key, &req).await;
    assert_ne!(payment["hold"]["purchased"], "0");
    let (a, b) = tokio::join!(
        call(&c, &token, "submit", Some(&key), &payment),
        call(&c, &token, "submit", Some(&key), &payment)
    );
    assert_eq!(a.0, 200, "{}", a.1);
    assert_eq!(a, b);
    let real = execute_trial(&c, connection, node, journal).await;
    let (charge, verified, used, held, spent, links, slots): (i64, bool, i32, i64, i64, i64, i64) =
        sqlx::query_as(
            "SELECT r.charge,r.verified,l.used_jobs,l.held,l.spent,
         (SELECT count(*) FROM personal_invites WHERE listing_id IS NOT NULL),
         (SELECT count(*) FROM personal_selected_slots) FROM personal_trial_receipts r
          JOIN personal_trial_holds h USING(job_id) JOIN personal_listings l USING(listing_id)
          WHERE h.invite_id IS NULL AND h.listing_id=$1::text::uuid",
        )
        .bind(&second)
        .fetch_one(pool)
        .await
        .expect("public settlement");
    assert!(verified && charge > 0);
    assert_eq!((used, held, spent, links, slots), (1, 0, charge, 0, 0));
    assert_eq!(stats().await, (0, 0, 1002 - charge, 0, 0, 0));
    let bill = call(&c, &token, &format!("assessment/{key}"), None, &Value::Null).await;
    assert_eq!(bill.1["verified"], true, "{}", bill.1);
    operator(&["unlist", &second]);
    assert_eq!(
        call(&c, &token, "submit", Some(&key), &payment).await.1["job_id"],
        a.1["job_id"]
    );
    real.close();
    gateway.stop().await;
    println!(
        "PERSONAL_SELECTION stale=denied fallback=denied slots=1 public_links=0 mixed_fixture=true charge={charge} receipt=true"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn free_order() {
    let (c, gateway, connection, node, journal, token, _) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    operator(&["start", "--sandbox-funds"]);
    sqlx::query("UPDATE wallets SET gift=0,earned=0,purchased=0 WHERE owner_id=$1")
        .bind(&c.f.owner)
        .execute(pool)
        .await
        .expect("zero wallet");
    let free = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        SELECT $1,node_id,execution_profile_id,meter_profile_digest,0,0,output_limit,0 FROM text_prices WHERE price_version=$2")
        .bind(&free).bind(&c.price).execute(pool).await.expect("reviewed zero tariff");
    // A paid listing does not authorize the zero tariff on the same node.
    operator(&[
        "list-node",
        "--provider",
        &c.f.d.owner,
        "--node",
        &c.f.d.node,
        "--max-credits",
        "900",
        "--max-jobs",
        "1",
        "--hours",
        "1",
        "--price-version",
        &c.price,
    ]);
    let query = json!({"scope":{"friends":true,"public":true},"model_version":c.f.request.model_version,
        "region":"jp","maximum":"0","input_units":11,"output_limit":32,"preference":"balanced"});
    let lookup = || async {
        let (code, view) = call(&c, &token, "offers/search", Some("free"), &query).await;
        assert_eq!(code, 200, "{view}");
        view["candidates"].as_array().expect("directory").clone()
    };
    assert!(lookup().await.is_empty());
    let grant = operator(&[
        "invite",
        "--node",
        &c.f.d.node,
        "--buyer",
        &c.f.owner,
        "--hours",
        "1",
        "--max-jobs",
        "1",
        "--max-credits",
        "0",
        "--price-version",
        &free,
        "--approve-free",
    ]);
    let rows = lookup().await;
    assert_eq!(rows.len(), 1);
    let (code, status) = call(&c, &token, "offers/status", None, &Value::Null).await;
    assert_eq!(code, 200, "{status}");
    assert_eq!(status["version"], 2);
    assert_eq!(status["sandbox_funds"], true);
    assert_eq!(
        status["routes"]
            .as_array()
            .expect("friend and public")
            .len(),
        2
    );
    assert_eq!(status["routes"][0]["source"], "friend_grant");
    assert_eq!(
        status["routes"][0]["provider_alias"],
        rows[0]["provider_alias"]
    );
    assert_eq!(status["routes"][0]["free"], true);
    assert_eq!(status["routes"][0]["eligible"], true);
    assert_eq!(status["routes"][0]["amount_left"], "0");
    assert_eq!(status["routes"][1]["source"], "public_listing");
    assert_eq!(status["routes"][1]["free"], false);
    assert!(!status.to_string().contains(&c.f.d.node));
    let candidate: orange_protocol::personal_sharing::Candidate =
        serde_json::from_value(rows[0].clone()).expect("free projection");
    assert_eq!(
        candidate.source,
        orange_protocol::personal_sharing::Source::FriendGrant
    );
    let key = Uuid::new_v4().to_string();
    let req = json!({"user_id":c.f.user,"owner_id":c.f.owner,"invocation_id":key,"root_budget_id":c.budget,
        "prompt":"Reply only with the word orange.","search":query,"selection":candidate.selection(),
        "consent":"upload_single_message_for_quote_v1"});
    let approval = approve_selection(&c, &token, &key, &req).await;
    assert_eq!(approval["terms"]["quote"]["max_amount"], "0");
    assert_eq!(
        approval["hold"],
        json!({"gift":"0","earned":"0","purchased":"0"})
    );
    let (code, job) = call(&c, &token, "submit", Some(&key), &approval).await;
    assert_eq!(code, 200, "{job}");
    let id = job["job_id"].as_str().expect("original job");
    let live = execute_trial(&c, connection, node, journal).await;
    let correct:bool=sqlx::query_scalar("SELECT r.verified AND r.charge=0 AND r.reserved=0 AND r.provider_pending=0 AND r.platform_fee=0
        AND i.used_jobs=1 AND i.held=0 AND i.spent=0 AND i.max_credits=0
        AND w.gift+w.earned+w.purchased+w.reserved_gift+w.reserved_earned+w.reserved_purchased=0
        AND NOT EXISTS(SELECT FROM ledger_transactions WHERE business_key='reserve:'||r.job_id)
        AND NOT EXISTS(SELECT FROM provider_earning_origins WHERE job_id=r.job_id)
        AND NOT EXISTS(SELECT FROM personal_selected_slots WHERE job_id=r.job_id)
        FROM personal_trial_receipts r JOIN personal_trial_holds h USING(job_id)
        JOIN personal_invites i USING(invite_id) JOIN wallets w ON w.owner_id=r.buyer
        WHERE r.job_id=$1 AND i.invite_id=$2::text::uuid").bind(id).bind(grant["invite_id"].as_str().expect("friend id"))
        .fetch_one(pool).await.expect("zero receipt");
    assert!(correct);
    assert!(lookup().await.is_empty());
    let (_, after) = call(&c, &token, "offers/status", None, &Value::Null).await;
    assert_eq!(after["routes"][0]["source"], "public_listing");
    assert_eq!(after["routes"][1]["jobs_left"], 0);
    assert_eq!(after["routes"][1]["eligible"], false);
    let (code, replay) = call(&c, &token, "submit", Some(&key), &approval).await;
    assert_eq!(code, 200);
    assert_eq!(replay["job_id"], id);
    live.close();
    gateway.stop().await;
    println!(
        "PERSONAL_FREE initial=0 charged=0 reserve_postings=0 consumed_jobs=1 receipt=true earnings=0 replay=original"
    );
}
