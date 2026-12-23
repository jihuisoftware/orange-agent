//! Three separate personal identities use the real owner and buyer routers.
//! Only the winning, explicitly approved order reaches the isolated GPU.
use super::super::super::personal_result::{fetch, grant};
use super::super::first_order::sharing_owner::api;
use super::*;

pub(super) struct Race {
    pub token: String,
    pub accepted: last_slot::Attempt,
    loser: String,
    friend_won: bool,
    ordinary_user: String,
    ordinary_owner: String,
    before: (i64, i64),
    owner_token: String,
    grant_id: String,
    listing_id: String,
}

async fn balances(c: &Case, other: &str) -> (i64, i64) {
    sqlx::query_as(
        "SELECT a.gift+a.earned+a.purchased,b.gift+b.earned+b.purchased
       FROM wallets a CROSS JOIN wallets b WHERE a.owner_id=$1 AND b.owner_id=$2
       AND a.reserved_gift+a.reserved_earned+a.reserved_purchased=0
       AND b.reserved_gift+b.reserved_earned+b.reserved_purchased=0",
    )
    .bind(&c.f.owner)
    .bind(other)
    .fetch_one(c.f.d.store.pool())
    .await
    .expect("no residual holds")
}

async fn visible(c: &Case, buyer: &str) -> Vec<String> {
    let search = json!({"scope":{"friends":true,"public":true},"model_version":c.f.request.model_version,
        "region":"jp","maximum":"990","input_units":11,"output_limit":32,"preference":"balanced"});
    let (code, view) = call(c, buyer, "offers/search", Some("search"), &search).await;
    assert_eq!(code, 200);
    view["candidates"]
        .as_array()
        .expect("visible offers")
        .iter()
        .map(|r| r["source"].as_str().expect("source").to_owned())
        .collect()
}

async fn change(c: &Case, token: &str, operation: Value) -> String {
    let app = orange_control_plane::auth::routes::router(c.f.identity.clone());
    let request = json!({"user_id":c.f.d.user,"owner_id":c.f.d.owner,"node_id":c.f.d.node,
                       "confirmed":true,"operation":operation});
    let key = Uuid::new_v4().to_string();
    let receipt = api(&app, token, Some(&key), &request, 200).await;
    assert_eq!(api(&app, token, Some(&key), &request, 200).await, receipt);
    receipt["source_id"]
        .as_str()
        .expect("source identity")
        .to_owned()
}

pub(super) async fn compete(c: &Case, friend: &str, version: &str, public_first: bool) -> Race {
    let (user, owner, budget, public) = last_slot::other(c).await;
    let before = balances(c, &owner).await;
    let (_, owner_token) = grant(c, "supply:sharing", "ox1", &c.f.d.user, false).await;
    let app = orange_control_plane::auth::routes::router(c.f.identity.clone());
    let page = api(&app, &owner_token, None, &Value::Null, 200).await;
    let rate = page["rates"]
        .as_array()
        .expect("rates")
        .iter()
        .find(|r| r["price_version"] == version)
        .expect("live reviewed GPU rate");
    let terms = json!({"rate":rate,"max_jobs":1,"max_credits":"1000","approve_free":false,
                     "ends_unix":page["observed_unix"].as_i64().unwrap()+1800});
    assert!(visible(c, friend).await.is_empty() && visible(c, &public).await.is_empty());
    let grant_op = json!({"action":"grant","buyer":c.f.owner,"terms":terms});
    let publish = json!({"action":"publish","terms":terms});
    let old = change(c, &owner_token, grant_op.clone()).await;
    assert_eq!(visible(c, friend).await, ["friend_grant"]);
    assert!(visible(c, &public).await.is_empty());
    let listing_id = change(c, &owner_token, publish).await;
    let (stale, body) = selected(c, friend, false).await;
    let approval = approve_selection(c, friend, &stale, &body).await;
    change(
        c,
        &owner_token,
        json!({"action":"withdraw","source_id":old}),
    )
    .await;
    assert_eq!(visible(c, friend).await, ["public_listing"]);
    let grant_id = change(c, &owner_token, grant_op).await;
    assert_ne!(grant_id, old);
    assert_eq!(
        call(c, friend, "submit", Some(&stale), &approval).await.0,
        409
    );
    assert_eq!(balances(c, &owner).await, before);
    assert_eq!(visible(c, friend).await, ["friend_grant", "public_listing"]);
    assert_eq!(visible(c, &public).await, ["public_listing"]);
    let [a, b] = last_slot::compete(c, friend, &user, &owner, &budget, &public, public_first).await;
    let friend_won = a.reply.0 == 200;
    if public_first {
        assert!(!friend_won);
    }
    let (accepted, refused, token) = if friend_won {
        (a, b, friend.to_owned())
    } else {
        (b, a, public)
    };
    assert_eq!(refused.reply.0, 409);
    assert!(refused.reply.1.get("job_id").is_none());
    println!(
        "PERSONAL_GPU_RACE public_first={public_first} principals=3 sources=2 stale=denied winner={} loser_status=409 reason={}",
        if friend_won { "friend" } else { "public" },
        refused.reply.1["code"]
    );
    Race {
        token,
        accepted,
        loser: refused.key,
        friend_won,
        ordinary_user: user,
        ordinary_owner: owner,
        before,
        owner_token,
        grant_id,
        listing_id,
    }
}

impl Race {
    pub(super) async fn verify_settlement(self, c: &Case, job: &str, charge: i64) {
        let pool = c.f.d.store.pool();
        let winner = if self.friend_won {
            &c.f.owner
        } else {
            &self.ordinary_owner
        };
        let (friend, other) = balances(c, &self.ordinary_owner).await;
        let debits = (self.before.0 - friend, self.before.1 - other);
        assert_eq!(
            debits,
            if self.friend_won {
                (charge, 0)
            } else {
                (0, charge)
            }
        );
        // setup_priced_for_device creates and cancels exactly one unpriced
        // bootstrap job before the two buyers exist. Exclude only that ID.
        assert_ne!(job, c.f.job);
        let (jobs, loser, holds, reserves, issued, spent, balanced): (
            i64,
            i64,
            i64,
            i64,
            i64,
            i64,
            bool,
        ) = sqlx::query_as(
            "SELECT (SELECT count(*) FROM jobs WHERE job_id<>$9),
             (SELECT count(*) FROM jobs WHERE invocation_id=$2),
             (SELECT count(*) FROM personal_trial_holds),
             (SELECT count(*) FROM ledger_transactions WHERE business_key='reserve:'||$1),
             (g.used_jobs+l.used_jobs)::bigint, g.spent+l.spent,
             g.held=0 AND l.held=0 AND r.buyer=$3 AND r.provider=$4
             AND EXISTS(SELECT FROM jobs WHERE job_id=$9 AND execution_state='cancelled')
             AND r.charge=r.platform_fee+r.provider_pending AND r.provider_pending>0
             AND r.charge=$5 AND w.pending_earned=r.provider_pending
             AND g.used_jobs=CASE WHEN $6 THEN 1 ELSE 0 END
             AND g.spent=CASE WHEN $6 THEN $5 ELSE 0 END
             FROM personal_trial_receipts r JOIN wallets w ON w.owner_id=r.provider
             CROSS JOIN personal_invites g CROSS JOIN personal_listings l
             WHERE r.job_id=$1 AND g.invite_id=$7::text::uuid AND l.listing_id=$8::text::uuid",
        )
        .bind(job)
        .bind(&self.loser)
        .bind(winner)
        .bind(&c.f.d.owner)
        .bind(charge)
        .bind(self.friend_won)
        .bind(&self.grant_id)
        .bind(&self.listing_id)
        .bind(&c.f.job)
        .fetch_one(pool)
        .await
        .expect("exclusive settlement");
        assert_eq!(
            (jobs, loser, holds, reserves, issued, spent, balanced),
            (1, 0, 1, 1, 1, charge, true)
        );
        let path = format!(
            "/api/v1/automation/text-result/orders/{}/jobs/{job}",
            self.accepted.key
        );
        let mut buyer = None;
        for (id, allowed) in [
            (&c.f.user, self.friend_won),
            (&self.ordinary_user, !self.friend_won),
            (&c.f.d.user, false),
        ] {
            let (_, read) = grant(c, "text:result", "oy1", id, false).await;
            let (code, data) = fetch(c, &read, &path, false).await;
            if allowed {
                assert_eq!(code, 200);
                assert!(
                    !data["text"]
                        .as_str()
                        .expect("verified answer")
                        .trim()
                        .is_empty()
                );
                buyer = Some(read);
            } else {
                assert_eq!(code, 404);
                assert!(data.get("text").is_none());
            }
        }
        change(
            c,
            &self.owner_token,
            json!({"action":"withdraw","source_id":self.grant_id}),
        )
        .await;
        assert_eq!(
            fetch(c, &buyer.unwrap(), &path, false).await.0,
            if self.friend_won { 404 } else { 200 }
        );
        change(
            c,
            &self.owner_token,
            json!({"action":"unlist","source_id":self.listing_id}),
        )
        .await;
        println!(
            "PERSONAL_GPU_ISOLATION jobs=1 held=0 reserves=1 billed_buyers=1 losing_charge=0 usage=1 provider_balanced=true owner_read=404 loser_read=404 withdrawal_isolated=true"
        );
    }
}
