use super::*;

pub(super) async fn upper_rate(c: &Case) -> String {
    let peak = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        SELECT $1,node_id,execution_profile_id,meter_profile_digest,input_price+100,output_price+100,output_limit,fee_bps
        FROM text_prices WHERE price_version=$2")
        .bind(&peak).bind(&c.price).execute(c.f.d.store.pool()).await.expect("second reviewed price");
    peak
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn price_switch() {
    let (c, gateway, connection, node, journal, token, _) = trial_fixture().await;
    let pool = c.f.d.store.pool();
    let peak = upper_rate(&c).await;
    operator(&["start"]);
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
        "6",
        "--price-version",
        &c.price,
        "--peak-price",
        &peak,
    ]);
    let query = json!({"scope":{"friends":false,"public":true},"model_version":c.f.request.model_version,
        "region":"jp","maximum":"990","input_units":11,"output_limit":32,"preference":"balanced"});
    let visible = || async {
        let view = regional(&c, &token, &query, &[]).await;
        let rows = view["directory"]["candidates"].as_array().expect("offers");
        assert!(rows.len() <= 1);
        let first = rows.first()?;
        let offer = first["offer_id"].as_str().expect("offer");
        let version = &view["model"]["offers"][0]["price_version"];
        assert!(!view.to_string().contains(&peak));
        let matched = [&c.price, &peak]
            .into_iter()
            .find(|v| {
                version
                    == &orange_protocol::request_digest("personal-match-rate-v1", &(offer, v))
                        .expect("rate pin")
            })
            .expect("approved version");
        Some(json!(matched))
    };
    let capacity = format!(
        "capacity?region_id=jp&model_version={}&estimated_input_units=11&output_limit=32&max_amount=990",
        c.f.request.model_version
    );
    let (status, legacy) = call(&c, &token, &capacity, None, &Value::Null).await;
    assert_eq!(status, 200);
    assert_eq!(
        legacy["candidates"],
        json!([]),
        "cannot enumerate unapproved rates"
    );
    let raw = preparation(&c);
    assert_eq!(
        call(&c, &token, "review", Some(&raw.invocation_id), &json!(raw))
            .await
            .0,
        403
    );
    let engine = runtime();
    let (broker, supervisor) = broker(&c.f).await;
    let mut worker = CpuResources {
        connection,
        node_journal: node,
        journal,
        broker,
        supervisor,
    };
    let mut old = None;
    for n in 0..3 {
        assert_eq!(visible().await, Some(json!(c.price)));
        if n == 2 {
            let (key, req) = selected(&c, &token, true).await;
            let approval = approve_selection(&c, &token, &key, &req).await;
            old = Some((key, approval));
        }
        let (key, req) = selected(&c, &token, true).await;
        let payment = approve_selection(&c, &token, &key, &req).await;
        let (code, response) = call(&c, &token, "submit", Some(&key), &payment).await;
        assert_eq!(code, 200, "{response}");
        worker = run_delivery(&c, worker, &engine).await;
    }
    assert_eq!(visible().await, Some(json!(peak)));
    let (key, approval) = old.expect("base price quote");
    let (code, body) = call(&c, &token, "submit", Some(&key), &approval).await;
    assert_eq!(code, 409, "{body}");
    let state: (i64, i64, i32, i64, String) = sqlx::query_as(
        "SELECT
        (SELECT count(*) FROM personal_trial_holds WHERE charge>0),
        (SELECT count(*) FROM personal_selected_slots),used_jobs,held,
        current_personal_rate(price_pin,peak_price,clock_timestamp()+interval '16 minutes')
        FROM personal_listings",
    )
    .fetch_one(pool)
    .await
    .expect("no fourth reservation");
    assert_eq!(state, (3, 0, 3, 0, c.price.clone()));
    let (key, req) = selected(&c, &token, true).await;
    let _approved = approve_selection(&c, &token, &key, &req).await;
    sqlx::query("UPDATE text_prices SET enabled=false WHERE price_version=$1")
        .bind(&peak)
        .execute(pool)
        .await
        .expect("disable peak");
    assert_eq!(visible().await, None);
    worker.connection.close();
    gateway.stop().await;
    println!(
        "PERSONAL_PRICING paid=3 peak=true stale=denied next_holds=0 expiry_at_plus_16m=base disabled=hidden"
    );
}
