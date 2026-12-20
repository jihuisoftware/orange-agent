//! Logical partitions on a single writer. Only JP has a connected worker.
use super::*;
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn outage() {
    let (c, gateway, connection, _node, _journal, token, _) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    operator(&["start"]);
    let id = invite(&c, 1000);
    assert_eq!(
        operator(&["status"])["regions"]
            .as_array()
            .expect("regional inventory")
            .len(),
        4
    );
    let search = async |region: &str| {
        let query = json!({"scope":{"friends":true,"public":false},"model_version":c.f.request.model_version,
          "region":region,"maximum":"990","input_units":11,"output_limit":32,"preference":"balanced"});
        call(&c, &token, "offers/search", Some("regional"), &query).await
    };
    let switch = |region: &str, action: &str, epoch: i64| {
        let row = operator(&["region", region, action, "--epoch", &epoch.to_string()]);
        assert_eq!(row["epoch"], epoch + 1);
        assert_eq!(row["accepting"], action == "resume");
    };
    let (key, old) = selected(&c, &token, false).await;
    switch("hk", "pause", 1);
    assert_eq!(search("hk").await.0, 409);
    let approval = approve_selection(&c, &token, &key, &old).await;
    let (stale, request) = selected(&c, &token, false).await;
    switch("jp", "pause", 1);
    assert_eq!(search("jp").await.0, 409);
    for region in ["cn", "us"] {
        let (status, page) = search(region).await;
        assert_eq!(status, 200);
        assert_eq!(page["candidates"], json!([]));
    }
    switch("jp", "resume", 2);
    assert_eq!(
        call(&c, &token, "offers/review", Some(&stale), &request)
            .await
            .0,
        409
    );
    assert_eq!(
        call(&c, &token, "submit", Some(&key), &approval).await.0,
        409
    );
    let (new, req) = selected(&c, &token, false).await;
    let approved = approve_selection(&c, &token, &new, &req).await;
    let (status, submitted) = call(&c, &token, "submit", Some(&new), &approved).await;
    assert_eq!(status, 200, "{submitted}");
    let job = submitted["job_id"].as_str().expect("admission");
    let ready = || async {
        sqlx::query_scalar::<_, bool>("SELECT personal_trial_dispatch($1,$2)")
            .bind(job)
            .bind(&c.f.d.node)
            .fetch_one(pool)
            .await
            .expect("route authorization")
    };
    assert!(ready().await);
    switch("hk", "resume", 2);
    assert!(ready().await);
    switch("jp", "pause", 3);
    assert!(!ready().await);
    switch("jp", "resume", 4);
    assert!(!ready().await);
    assert_eq!(
        call(&c, &token, "submit", Some(&new), &approved).await.1["job_id"],
        job
    );
    c.f.d
        .store
        .cancel_queued(&c.f.owner, job, "regional-cancel")
        .await
        .expect("original release");
    let snapshot: (i64, i64, i64, i64, i64) = sqlx::query_as(
        "SELECT held,
          (SELECT count(*) FROM personal_selected_slots),
          (SELECT count(*) FROM personal_trial_holds),
          (SELECT count(*) FROM worker_execution_attempts),
          (SELECT reserved_gift+reserved_purchased+reserved_earned FROM wallets WHERE owner_id=$2)
          FROM personal_invites WHERE invite_id=$1::text::uuid",
    )
    .bind(id)
    .bind(&c.f.owner)
    .fetch_one(pool)
    .await
    .expect("no duplicate transaction");
    assert_eq!(snapshot, (0, 0, 1, 0, 0));
    connection.close();
    gateway.stop().await;
    println!(
        "PERSONAL_REGIONS logical=4 writers=1 worker=jp isolated=hk stale_search=denied old_quote=denied stale_dispatch=false replay=original held=0"
    );
}
