//! Only the disposable purchase database gets a virtual maturity clock.
//! Wallets and postings must be produced by the normal settlement and release paths.
use super::*;
use orange_control_plane::provider_earnings::prepare_reviews;

#[path = "../../support/finance_sessions.rs"]
mod finance;

pub(super) async fn mature(c: &Case, job: &str, units: i64) {
    let pool = c.f.d.store.pool();
    let isolated: bool =
        sqlx::query_scalar("SELECT current_database() ~ '^orange_trial_[0-9a-f]{32}$'")
            .fetch_one(pool)
            .await
            .expect("temporary database");
    assert!(isolated && (settling() || std::env::var_os("ORANGE_VOUCHER_CHECKER_URL").is_some()));
    let holding: bool = sqlx::query_scalar(
        "SELECT e.disposition='holding_period' AND e.units=$2
        AND w.earned=0 AND w.pending_earned=$2 AND w.reserved_earned=0
        FROM provider_earning_status e JOIN wallets w ON w.owner_id=e.provider_owner
        WHERE e.job_id=$1 AND e.buyer_owner=$3 AND e.provider_owner=$4",
    )
    .bind(job)
    .bind(units)
    .bind(&c.f.owner)
    .bind(&c.f.d.owner)
    .fetch_one(pool)
    .await
    .expect("original earning");
    assert!(holding);
    assert_eq!(
        prepare_reviews(pool, 100).await.expect("before maturity"),
        0
    );
    sqlx::raw_sql("CREATE OR REPLACE FUNCTION provider_credit_now() RETURNS timestamptz LANGUAGE sql VOLATILE AS $$ SELECT clock_timestamp()+interval '24 hours' $$")
        .execute(pool).await.expect("advance only the test review clock");
    let (first, second) = tokio::join!(prepare_reviews(pool, 100), prepare_reviews(pool, 100));
    assert_eq!(first.expect("first scan") + second.expect("racing scan"), 1);
}

pub(super) async fn release(c: &Case, purchase: &Settlement<'_>, desktop: &mut Desktop) {
    approve_income(c, purchase.job, purchase.units, Some((purchase, desktop))).await;
}

pub(super) async fn approve_income(
    c: &Case,
    job: &str,
    units: i64,
    merchant: Option<(&Settlement<'_>, &mut Desktop)>,
) {
    let db = &c.f.d.store;
    let pool = db.pool();
    let owner = &c.f.d.owner;
    let (case, original): (String, String) = sqlx::query_as(
        "SELECT case_id,source_transaction FROM provider_earning_status
          WHERE job_id=$1 AND provider_owner=$2 AND units=$3 AND disposition='ready_for_review'",
    )
    .bind(job)
    .bind(owner)
    .bind(units)
    .fetch_one(pool)
    .await
    .expect("reviewable earning");
    let finance = finance::Admin::new(db, owner).await;
    assert_ne!(finance.maker.id, finance.checker.id);
    let path = format!(
        "/admin/v1/reconciliation-cases/{case}/activity?environment=dev&scope_kind=tenant&scope_id={owner}"
    );
    let (preview, _) = finance
        .call(&finance.maker, "GET", &path, "", Value::Null, 200)
        .await;
    assert_eq!(preview["earning"]["units"], units.to_string());
    assert_eq!(preview["earning"]["source_transaction"], original);
    let request = json!({"scope":{"environment":"dev","kind":"tenant","scope_id":owner},"target_version":preview["version"],
        "ticket_id":"earned-review","reason":"Verified original personal sandbox purchase and delivery","action_type":"case.update",
        "payload":{"change":"release_earning","case_id":case,"job_id":job}});
    let (action, tag) = finance
        .call(
            &finance.maker,
            "POST",
            "/admin/v1/actions",
            "",
            request,
            201,
        )
        .await;
    let base = format!(
        "/admin/v1/actions/{}",
        action["action_id"].as_str().expect("action id")
    );
    let approve = json!({"decision":"approve","payload_digest":action["payload_digest"],"policy_version":action["policy_version"],"reason":"Checked maturity and pending source transaction"});
    finance
        .call(
            &finance.maker,
            "POST",
            &format!("{base}/approvals"),
            &tag,
            approve.clone(),
            403,
        )
        .await;
    let (_, approved) = finance
        .call(
            &finance.checker,
            "POST",
            &format!("{base}/approvals"),
            &tag,
            approve,
            200,
        )
        .await;
    let execute = json!({"payload_digest":action["payload_digest"],"policy_version":action["policy_version"]});

    if let Some((purchase, desktop)) = merchant {
        // Approval alone must not allow a release when the funding lot
        // becomes disputed between independent approval and execution.
        dispute::hold(c, purchase).await;
        finance
            .call(
                &finance.maker,
                "POST",
                &format!("{base}/execute"),
                &approved,
                execute.clone(),
                409,
            )
            .await;
        desktop.signal("income-held");
        desktop.wait_for("held-read.json").await;
        dispute::clear(c, purchase).await;
        desktop.signal("income-reviewable");
        desktop.wait_for("reviewable-read.json").await;
    }
    finance
        .call(
            &finance.maker,
            "POST",
            &format!("{base}/execute"),
            &approved,
            execute,
            202,
        )
        .await;
    assert_eq!(prepare_reviews(pool, 100).await.expect("rescan"), 0);
    let entries:Vec<(String,i64)>=sqlx::query_as("SELECT l.account,l.amount FROM ledger_entries l
        JOIN ledger_transactions t USING(transaction_id) JOIN provider_earning_releases r USING(transaction_id)
        JOIN provider_earning_status e USING(job_id)
        WHERE t.business_key=$1 AND r.job_id=$2 AND e.disposition='released' ORDER BY l.account")
        .bind(format!("provider-release:{job}")).bind(job).fetch_all(pool).await.expect("original release");
    assert_eq!(
        entries,
        [
            (format!("{owner}:earned:available"), units),
            (format!("{owner}:earned:pending"), -units)
        ]
    );
}
