//! Four logical processing regions on one writer and four mTLS sessions.
//! The benchmark measures Axum handler calls, not WAN or inference throughput.
use super::*;
use futures_util::{StreamExt, stream};
#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn outage() {
    let (c, gateway, mut connection, mut node, _journal, token, _) = trial_fixture().await;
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
    let mut extra = Vec::new();
    for (region, cert) in [
        ("us", "client-ab"),
        ("hk", "client-ac"),
        ("cn", "client-ad"),
    ] {
        let d = device(cert).await;
        sqlx::query("UPDATE nodes SET region_id=$1 WHERE node_id=$2")
            .bind(region)
            .bind(&d.node)
            .execute(pool)
            .await
            .expect("region");
        sqlx::query("INSERT INTO wallets(owner_id) VALUES($1) ON CONFLICT DO NOTHING")
            .bind(&d.owner)
            .execute(pool)
            .await
            .expect("provider wallet");
        let (other, node, journal) = idle_for_device(&d, &gateway).await;
        let version = format!("zz-{region}");
        sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
            SELECT $1,$2,execution_profile_id,meter_profile_digest,500,1000,output_limit,fee_bps
            FROM text_prices WHERE price_version=$3")
            .bind(&version).bind(&d.node).bind(&c.price).execute(pool).await.expect("regional rate");
        operator(&[
            "list-node",
            "--provider",
            &d.owner,
            "--node",
            &d.node,
            "--hours",
            "1",
            "--max-jobs",
            "2",
            "--max-credits",
            "1000",
            "--price-version",
            &version,
        ]);
        if region == "us" {
            // Earlier unlisted rates must never hide the approved one behind
            // the old 100-price global cutoff.
            sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
                SELECT '000-catalog-'||seq,$1,execution_profile_id,meter_profile_digest,20,50,output_limit,fee_bps
                FROM text_prices CROSS JOIN generate_series(1,110) seq WHERE price_version=$2")
              .bind(&d.node).bind(&version).execute(pool).await.expect("unlisted rates");
        }
        extra.push((d, other, node, journal));
    }
    let spec = json!({"scope":{"friends":true,"public":true},"region":"hk",
          "model_version":c.f.request.model_version,"input_units":11,"output_limit":32,
          "maximum":"990","preference":"balanced"});
    let all = ["us", "jp", "cn"];
    let request = json!({"search":spec,"additional_regions":all,"model_sha256":c.f.model_sha});
    let run = async |q: &Value| call(&c, &token, "offers/match", Some("read"), q).await;
    let (status, models) = call(&c, &token, "models", None, &Value::Null).await;
    assert_eq!(status, 200);
    assert_eq!(models["data"][0]["offers"], json!([]));
    let indexes = std::env::var_os("ORANGE_TEST_REGION_FILE");
    if let Some(path) = indexes.as_ref() {
        let path = std::path::Path::new(path);
        c.f.objects
            .configure_regional_indexes(path)
            .expect("isolated indexes");
        // No implicit single-writer fallback while bootstrapping.
        assert_eq!(run(&request).await.0, 503);
        assert_eq!(search("jp").await.0, 200);
        for _ in 0..2 {
            c.f.objects
                .refresh_regional_indexes()
                .await
                .expect("catch up");
        }
        let endpoints: Vec<Value> = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        for e in endpoints {
            use sqlx::postgres::{PgConnectOptions, PgPoolOptions};
            let region = e["region"].as_str().unwrap();
            let db = PgPoolOptions::new()
                .max_connections(1)
                .connect_with(
                    PgConnectOptions::new_without_pgpass()
                        .host(e["address"].as_str().unwrap())
                        .port(e["port"].as_u64().unwrap() as u16)
                        .database(e["database"].as_str().unwrap())
                        .username(e["username"].as_str().unwrap())
                        .password(e["password"].as_str().unwrap()),
                )
                .await
                .expect("test index");
            let ids: Vec<String> = sqlx::query_scalar(
                "SELECT origin::text FROM orange_index.postings ORDER BY origin",
            )
            .fetch_all(&db)
            .await
            .unwrap();
            let expected:Vec<String>=sqlx::query_scalar("SELECT listing_id::text FROM personal_listings
                JOIN nodes USING(node_id) WHERE region_id=$1 AND stopped IS NULL ORDER BY listing_id")
                .bind(region).fetch_all(pool).await.unwrap();
            assert_eq!(ids, expected);
            assert_eq!(ids.len(), usize::from(region != "jp"));
            let columns:Vec<String>=sqlx::query_scalar("SELECT column_name::text FROM information_schema.columns
                WHERE table_schema='orange_index' AND table_name='postings' ORDER BY ordinal_position")
                .fetch_all(&db).await.unwrap();
            assert_eq!(columns, ["origin", "model", "ceiling", "ends"]);
            if region == "hk" {
                let mut lock = db.begin().await.unwrap();
                sqlx::query("LOCK TABLE orange_index.postings IN ACCESS EXCLUSIVE MODE")
                    .execute(&mut *lock)
                    .await
                    .unwrap();
                let (status, page) = run(&request).await;
                assert_eq!(status, 503);
                assert!(page.get("directory").is_none());
                assert_eq!(search("jp").await.0, 200);
                let mut us = request.clone();
                us["search"]["region"] = json!("us");
                us["additional_regions"] = json!([]);
                assert_eq!(run(&us).await.0, 200);
                lock.rollback().await.unwrap();
                sqlx::query("UPDATE orange_index.cursor_state SET refreshed_at=clock_timestamp()-interval '1 minute'")
                    .execute(&db).await.unwrap();
                assert_eq!(run(&request).await.0, 409);
                c.f.objects
                    .refresh_regional_indexes()
                    .await
                    .expect("heartbeat");
                let tip: String =
                    sqlx::query_scalar("SELECT tip::text FROM orange_index.cursor_state")
                        .fetch_one(&db)
                        .await
                        .unwrap();
                sqlx::query("UPDATE orange_index.cursor_state SET tip=gen_random_uuid()")
                    .execute(&db)
                    .await
                    .unwrap();
                assert!(c.f.objects.refresh_regional_indexes().await.is_err());
                assert_eq!(run(&request).await.0, 409);
                sqlx::query("UPDATE orange_index.cursor_state SET tip=$1::text::uuid")
                    .bind(tip)
                    .execute(&db)
                    .await
                    .unwrap();
            }
            db.close().await;
        }
    }
    let page = regional(&c, &token, &spec, &all).await;
    assert_eq!(page["regions"], json!(["hk", "us", "jp", "cn"]));
    assert_eq!(
        page["directory"]["candidates"]
            .as_array()
            .expect("all regions")
            .iter()
            .map(|v| v["region"].as_str().unwrap_or(""))
            .collect::<Vec<_>>(),
        ["jp", "hk", "us", "cn"]
    );
    for (device, ..) in &extra {
        assert!(!page.to_string().contains(&device.owner));
        assert!(!page.to_string().contains(&device.node));
    }
    assert!(!page.to_string().contains("zz-"));
    let mut cost = request.clone();
    cost["search"]["preference"] = json!("cost");
    let (code, sorted) = run(&cost).await;
    assert_eq!(code, 200);
    assert_eq!(sorted["directory"]["candidates"][0]["region"], "hk");
    let mut public = cost.clone();
    public["search"]["scope"]["friends"] = json!(false);
    let (code, page) = run(&public).await;
    assert_eq!(code, 200);
    assert_eq!(page["model"]["offers"].as_array().expect("scoped").len(), 3);
    assert!(
        page["directory"]["candidates"]
            .as_array()
            .expect("offers")
            .iter()
            .all(|r| r["source"] == "public_listing")
    );
    let mut invalid = request.clone();
    invalid["prompt"] = json!("must not accept private content");
    assert_eq!(run(&invalid).await.0, 422);
    for regions in [
        json!(["us", "hk"]),
        json!(["jp", "jp"]),
        json!(["de"]),
        json!(["us", "jp", "us", "cn"]),
    ] {
        let mut q = request.clone();
        q["additional_regions"] = regions;
        assert_eq!(run(&q).await.0, 422);
    }
    let mut mismatched = request.clone();
    mismatched["model_sha256"] = json!("f".repeat(64));
    assert_eq!(run(&mismatched).await.0, 409);
    let mut guard = pool.begin().await.expect("regional update");
    sqlx::query("SELECT epoch FROM personal_regions WHERE region_id='hk' FOR UPDATE")
        .fetch_one(&mut *guard)
        .await
        .expect("lock");
    assert_eq!(
        tokio::time::timeout(Duration::from_secs(2), run(&request))
            .await
            .expect("fail closed on locked region")
            .0,
        409
    );
    assert_eq!(search("jp").await.0, 200);
    guard.rollback().await.expect("restore");
    // Each principal sees a different permission set, even with identical
    // model and region filters. Only authorized results enter the top ten.
    let (_, _, _, other) = super::last_slot::other(&c).await;
    let started = std::time::Instant::now();
    let mut times = Vec::new();
    let seconds = std::env::var("ORANGE_PERSONAL_MATCH_SECONDS")
        .ok()
        .map(|s| s.parse::<u64>().expect("seconds"))
        .unwrap_or(0);
    assert!(seconds <= 120);
    let mut waves = 0_u64;
    let mut refusals = 0;
    let mut unaffected = 0;
    while waves < 8 || started.elapsed() < Duration::from_secs(seconds) {
        waves += 1;
        if indexes.is_some() && waves.is_multiple_of(12) {
            c.f.objects
                .refresh_regional_indexes()
                .await
                .expect("scheduled refresh");
        }
        connection
            .heartbeat_node_control("priced-test", &mut node)
            .await
            .expect("friend heartbeat");
        for (_, conn, peer, _) in &mut extra {
            conn.heartbeat_node_control("priced-test", peer)
                .await
                .expect("public heartbeat");
        }
        if seconds > 0 && waves.is_multiple_of(8) {
            // Hold one region update across two concurrent request streams:
            // global matching must fail closed, JP-only stays serviceable.
            let mut lock = pool.begin().await.expect("fault tx");
            sqlx::query("SELECT epoch FROM personal_regions WHERE region_id='hk' FOR UPDATE")
                .fetch_one(&mut *lock)
                .await
                .expect("changing region");
            let outage = async |i: u32| {
                if i.is_multiple_of(2) {
                    let (status, body) = run(&request).await;
                    assert_eq!(status, 409);
                    assert!(body.get("directory").is_none() && body.get("model").is_none());
                } else {
                    let (status, page) = search("jp").await;
                    assert_eq!(status, 200);
                    assert_eq!(
                        page["candidates"].as_array().expect("JP unaffected").len(),
                        1
                    );
                }
            };
            tokio::time::timeout(
                Duration::from_secs(5),
                stream::iter(0..16)
                    .map(outage)
                    .buffer_unordered(16)
                    .collect::<Vec<_>>(),
            )
            .await
            .expect("bounded outage");
            refusals += 8;
            unaffected += 8;
            lock.rollback().await.expect("clear fault");
        }
        let read = async |n: u32| {
            let start = std::time::Instant::now();
            let friend = n.is_multiple_of(2);
            let (status, page) = call(
                &c,
                if friend { &token } else { &other },
                "offers/match",
                Some("load"),
                &request,
            )
            .await;
            let elapsed = start.elapsed().as_micros();
            assert_eq!(status, 200, "{page}");
            let offers = page["directory"]["candidates"]
                .as_array()
                .expect("inventory");
            assert_eq!(offers.len(), if friend { 4 } else { 3 });
            assert_eq!(
                offers
                    .iter()
                    .filter(|o| o["source"] == "friend_grant")
                    .count(),
                usize::from(friend)
            );
            assert_eq!(offers[0]["region"], if friend { "jp" } else { "hk" });
            assert_eq!(
                offers.len(),
                page["model"]["offers"]
                    .as_array()
                    .expect("bounded prices")
                    .len()
            );
            elapsed
        };
        let values: Vec<_> = stream::iter(0..32)
            .map(read)
            .buffer_unordered(16)
            .collect()
            .await;
        times.extend(values);
    }
    let elapsed = started.elapsed().as_micros();
    times.sort_unstable();
    assert_eq!(times.len(), waves as usize * 32);
    assert!(times.len() >= 256);
    let percentile = |n: usize| times[(n * times.len()).div_ceil(100) - 1];
    let side_effects:(i64,i64,i64)=sqlx::query_as("SELECT (SELECT count(*) FROM personal_trial_holds),
        (SELECT count(*) FROM personal_text_reviews),(SELECT count(*) FROM personal_selected_slots)")
        .fetch_one(pool).await.expect("advisory only");
    assert_eq!(side_effects, (0, 0, 0));
    println!(
        "PERSONAL_REGION_LOAD samples={} buyers=2 inflight=16 elapsed_us={elapsed} p50_us={} p95_us={} p99_us={} expected_409={refusals} unaffected_jp={unaffected} errors=0 effects=0",
        times.len(),
        percentile(50),
        percentile(95),
        percentile(99)
    );
    if indexes.is_some() {
        let moved = &extra[1].0.node;
        sqlx::query("UPDATE nodes SET region_id='cn' WHERE node_id=$1")
            .bind(moved)
            .execute(pool)
            .await
            .expect("move retires posting");
        assert_eq!(run(&request).await.0, 409);
        assert_eq!(search("jp").await.0, 200);
        c.f.objects
            .refresh_regional_indexes()
            .await
            .expect("remove retired posting");
        let (code, page) = run(&request).await;
        assert_eq!(code, 200);
        assert_eq!(page["directory"]["candidates"].as_array().unwrap().len(), 3);
        println!(
            "PERSONAL_INDEX databases=4 independent=us isolated=hk grants=private stalled=503 expired=409 fork=409 lag=409 move=retired"
        );
    }
    let (key, old) = selected(&c, &token, false).await;
    switch("hk", "pause", 1);
    let (code, denied) = run(&request).await;
    assert_eq!(code, 409);
    assert!(denied.get("directory").is_none());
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
    for (_, conn, ..) in extra {
        conn.close();
    }
    connection.close();
    gateway.stop().await;
    println!(
        "PERSONAL_REGIONS logical=4 writers=1 mtls_workers=4 unlisted_prices=110 scoped_rates=true isolated=hk stale_search=denied old_quote=denied stale_dispatch=false replay=original held=0"
    );
}
