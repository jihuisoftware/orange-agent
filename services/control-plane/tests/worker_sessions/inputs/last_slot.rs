//! Two real personal identities in a disposable DB race for one shared slot.
//! Measure only in-process HTTP handler calls. No WAN or GPU claim.
use super::super::personal_result::grant;
use super::*;
use futures_util::{StreamExt, stream};

pub(super) async fn other(c: &Case) -> (String, String, String, String) {
    let pool = c.f.d.store.pool();
    let user = Uuid::new_v4().to_string();
    let owner = Uuid::new_v4().to_string();
    let budget = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
        .bind(&owner)
        .execute(pool)
        .await
        .expect("public buyer");
    sqlx::query("INSERT INTO wallets(owner_id,gift) VALUES($1,1000)")
        .bind(&owner)
        .execute(pool)
        .await
        .expect("test credits");
    sqlx::query("INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES($1,'slot-fixture',$1,$2)")
        .bind(&user).bind(&owner).execute(pool).await.expect("user");
    sqlx::query("INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES($1,$2,$1,1000)")
        .bind(&budget).bind(&owner).execute(pool).await.expect("budget");
    let (_, token) = grant(c, "text:order", "ot1", &user, false).await;
    (user, owner, budget, token)
}

pub(super) struct Attempt {
    pub(super) key: String,
    pub(super) approved: Value,
    pub(super) reply: (u16, Value),
}

// Both buyers must consent independently. Shared by the local pre-dispatch
// race and the physical GPU settlement test.
pub(super) async fn compete(
    c: &Case,
    token: &str,
    user: &str,
    owner: &str,
    budget: &str,
    public: &str,
    public_first: bool,
) -> [Attempt; 2] {
    let (ka, ra) = selected(c, token, false).await;
    let a = approve_selection(c, token, &ka, &ra).await;
    let (kb, mut rb) = selected(c, public, true).await;
    rb["user_id"] = json!(user);
    rb["owner_id"] = json!(owner);
    rb["root_budget_id"] = json!(budget);
    // An offer for A is not usable by another eligible buyer on the same listing.
    let (_, different) = selected(c, token, true).await;
    let mut swapped = rb.clone();
    swapped["selection"] = different["selection"].clone();
    assert_ne!(
        call(c, public, "offers/review", Some(&kb), &swapped)
            .await
            .0,
        200
    );
    let (code, raw) = call(c, public, "offers/review", Some(&kb), &rb).await;
    assert_eq!(code, 200, "{raw}");
    let review: Review = serde_json::from_value(raw).expect("public approval");
    let b = json!(Approval {
        hold: review
            .preview(user, owner, Duration::ZERO)
            .expect("public preview"),
        terms: review.terms,
        consent: Consent::RemoteTextAndPersonalHoldV1,
    });
    let friend_order = call(c, token, "submit", Some(&ka), &a);
    let public_order = call(c, public, "submit", Some(&kb), &b);
    let (left, right) = if public_first {
        // Deliberately reserve through the public offer before testing
        // that a friend cannot take that same in-flight reservation.
        let accepted = public_order.await;
        assert_eq!(accepted.0, 200);
        (friend_order.await, accepted)
    } else {
        tokio::join!(friend_order, public_order)
    };
    let mut codes = [left.0, right.0];
    codes.sort();
    assert_eq!(codes, [200, 409], "left={left:?},right={right:?}");
    [
        Attempt {
            key: ka,
            approved: a,
            reply: left,
        },
        Attempt {
            key: kb,
            approved: b,
            reply: right,
        },
    ]
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn race_last_slot() {
    let (c, gateway, connection, _node, _journal, token, _) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    let (user, owner, budget, public) = other(&c).await;
    operator(&["start"]);
    let friend = invite(&c, 1000);
    let listing = operator(&[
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
        "1",
    ]);
    let listing_id = listing["listing_id"].as_str().expect("listing identity");
    let query = json!({"scope":{"friends":true,"public":true},"model_version":c.f.request.model_version,
        "region":"jp","maximum":"990","input_units":11,"output_limit":32,"preference":"balanced"});
    let started = std::time::Instant::now();
    let read = async |n: u32| {
        let at = std::time::Instant::now();
        let private = n.is_multiple_of(2);
        let (code, d) = call(
            &c,
            if private { &token } else { &public },
            "offers/search",
            Some("measure"),
            &query,
        )
        .await;
        let latency = at.elapsed().as_micros();
        assert_eq!(code, 200, "{d}");
        let rows = d["candidates"].as_array().expect("scope");
        assert_eq!(rows.len(), if private { 2 } else { 1 });
        assert_eq!(
            rows[0]["source"],
            if private {
                "friend_grant"
            } else {
                "public_listing"
            }
        );
        latency
    };
    let mut samples: Vec<_> = stream::iter(0..128)
        .map(|n| read(n))
        .buffer_unordered(32)
        .collect()
        .await;
    let elapsed = started.elapsed().as_micros();
    samples.sort_unstable();
    println!(
        "PERSONAL_CATALOG samples=128 inflight_limit=32 elapsed_us={elapsed} p50_us={} p95_us={} p99_us={} endpoint=in_process regions=1 devices=1",
        samples[63], samples[121], samples[126]
    );

    let [
        Attempt {
            key: ka,
            approved: a,
            reply: left,
        },
        Attempt {
            key: kb,
            approved: b,
            reply: right,
        },
    ] = compete(&c, &token, &user, &owner, &budget, &public, false).await;
    let won = left.0 == 200;
    let (approved, invocation, winner, bearer, answer) = if won {
        (&a, &ka, &c.f.owner, &token, &left.1)
    } else {
        (&b, &kb, &owner, &public, &right.1)
    };
    let max: i64 = approved["terms"]["quote"]["max_amount"]
        .as_str()
        .expect("approval")
        .parse()
        .expect("credits");
    let job = answer["job_id"].as_str().expect("accepted job");
    let snapshot = || async {
        sqlx::query_as::<_,(i64,i64,i64,i64,i64,i64,i64,i64)>(
          "SELECT (SELECT count(*) FROM jobs WHERE invocation_id IN($1,$2)),
            (SELECT count(*) FROM personal_selected_slots),
            (SELECT count(*) FROM personal_text_approvals),
            (SELECT sum(reserved_gift+reserved_earned+reserved_purchased)::bigint FROM wallets WHERE owner_id IN($3,$4)),
            (SELECT sum(reserved)::bigint FROM budget_roots WHERE owner_id IN($3,$4)),
            (SELECT sum(held)::bigint FROM personal_invites)+(SELECT sum(held)::bigint FROM personal_listings),
            (SELECT sum(used_jobs)::bigint FROM personal_invites)+(SELECT sum(used_jobs)::bigint FROM personal_listings),
            (SELECT count(*) FROM ledger_transactions l JOIN jobs j ON l.business_key='reserve:'||j.job_id WHERE j.invocation_id IN($1,$2))")
        .bind(&ka).bind(&kb).bind(&c.f.owner).bind(&owner).fetch_one(pool).await.expect("slot and balances")
    };
    assert_eq!(snapshot().await, (1, 1, 1, max, max, max, 1, 1));
    let eligible = || async {
        sqlx::query_scalar::<_, bool>("SELECT personal_trial_dispatch($1,$2)")
            .bind(job)
            .bind(&c.f.d.node)
            .fetch_one(pool)
            .await
            .expect("dispatch gate")
    };
    assert!(eligible().await);
    // Withdraw only the winner. No channel switch or inference started.
    if won {
        operator(&["withdraw", &friend]);
    } else {
        operator(&["unlist", listing_id]);
    }
    assert!(!eligible().await);
    c.f.d
        .store
        .cancel_queued(winner, job, "withdraw-before-start")
        .await
        .expect("release");
    let (status, prior) = call(&c, bearer, "submit", Some(invocation), approved).await;
    assert_eq!(status, 200);
    assert_eq!(prior["job_id"], job);
    assert_eq!(snapshot().await, (1, 0, 1, 0, 0, 0, 1, 1));
    let attempts: i64 =
        sqlx::query_scalar("SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1")
            .bind(job)
            .fetch_one(pool)
            .await
            .expect("attempts");
    assert_eq!(attempts, 0);
    connection.close();
    gateway.stop().await;
    println!(
        "PERSONAL_SLOT buyers=2 permissions=2 slots=1 jobs=1 reservations=1 stale_dispatch=false attempts=0 held_after_cancel=0"
    );
}
