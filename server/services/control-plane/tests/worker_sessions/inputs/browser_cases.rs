//! Actual browser plus owned API/Worker/Counter. Session, price and enrollment
//! remain explicit development fixtures; no production identity/payment claim.
#[path = "privacy_observations.rs"]
mod privacy_observations;
use super::*;
#[path = "cloud_model_browser.rs"]
mod hosted;
#[path = "team_text_fixture.rs"]
mod team_text;
#[tokio::test]
async fn actual_browser_quote_model_settlement_cleanup_and_deleted_content() {
    use super::super::host_cases as host;
    use std::{os::unix::fs::PermissionsExt, process::Stdio};
    use tokio::{
        io::{AsyncBufReadExt, BufReader},
        process::Command,
    };
    let c = setup_priced("client-dk").await;
    let placement_region = std::env::var("ORANGE_TEST_BOUND_WEB_PLACEMENT").ok();
    if let Some(region) = &placement_region {
        assert_eq!(region, "jp");
        sqlx::query("UPDATE nodes SET region_id=$2 WHERE node_id=$1")
            .bind(&c.f.d.node)
            .bind(region)
            .execute(c.f.d.store.pool())
            .await
            .expect("development region fixture");
    }
    let team = if std::env::var_os("ORANGE_TEAM_TEXT_BROWSER").is_some() {
        Some(team_text::Allocation::seed(c.f.d.store.pool(), &c.f.user, &c.f.owner).await)
    } else {
        None
    };
    let payer = team
        .as_ref()
        .map_or(c.f.owner.as_str(), |t| t.owner.as_str());
    let p = profile();
    let worker_root = runtime();
    let meter_root = runtime();
    let worker_config = host::configuration_port(&c.f, 1, &p, worker_root.path());
    host::enable_outputs(&worker_config);
    let mut worker_value: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&worker_config).expect("config")).expect("JSON");
    let timed = std::env::var_os("ORANGE_TEST_STREAM_TIMING").is_some();
    if timed {
        worker_value["report_text_latency"] = serde_json::json!(true);
    }
    worker_value["confirm_cleanup"] = serde_json::json!(true);
    std::fs::write(
        &worker_config,
        serde_json::to_vec(&worker_value).expect("JSON"),
    )
    .expect("private config");
    let config_root = runtime();
    let tls = PathBuf::from(std::env::var("ORANGE_WORKER_TLS_DIR").expect("TLS"));
    let gateway_config = config_root.path().join("gateway.json");
    let meter_config = config_root.path().join("meter.json");
    for (path, value) in [
        (
            &gateway_config,
            serde_json::json!({"gateway_instance_id":Uuid::new_v4().to_string(),"server_certificate_file":tls.join("server.pem"),"server_key_file":tls.join("server.key"),"client_ca_file":tls.join("ca.pem")}),
        ),
        (
            &meter_config,
            serde_json::json!({"protocol":1,"runtime_directory":meter_root.path(),"executable":p.executable,"executable_sha256":p.executable_sha256,"model":p.model,"model_sha256":p.model_sha256,"model_bytes":p.model_bytes,"model_version":p.model_version,"context_tokens":p.context_tokens}),
        ),
    ] {
        std::fs::write(path, serde_json::to_vec(&value).expect("JSON")).expect("private config");
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600)).expect("private");
    }
    let identity_config = config_root.path().join("user.json");
    let mut identity: serde_json::Value = serde_json::from_slice(
        &std::fs::read(std::env::var("ORANGE_TEST_USER_CONFIG_FILE").expect("identity config"))
            .expect("private identity config"),
    )
    .expect("JSON");
    let port = std::env::var("ORANGE_WEB_COMPUTE_QA_PORT").unwrap_or_else(|_| "43127".into());
    assert!(matches!(port.as_str(), "43127" | "43128"));
    let user_origin = format!("https://127.0.0.1:{port}");
    identity["user_origin"] = serde_json::json!(user_origin);
    std::fs::write(
        &identity_config,
        serde_json::to_vec(&identity).expect("JSON"),
    )
    .expect("private identity clone");
    std::fs::set_permissions(&identity_config, std::fs::Permissions::from_mode(0o600))
        .expect("private");
    c.f.objects.drain().await.expect("old writer drain");
    drop(c.f.objects);
    c.meter.shutdown().await.expect("old counter stopped");
    let mut connector_env = std::collections::BTreeMap::new();
    if let Some(path) = std::env::var_os("ORANGE_MODEL_CONNECTOR_FIXTURE") {
        let mut source: serde_json::Value =
            serde_json::from_slice(&std::fs::read(path).expect("private connector config"))
                .expect("connector fixture");
        source["owner_id"] = serde_json::json!(c.f.owner);
        let file = config_root.path().join("s3-registration.json");
        std::fs::write(&file, serde_json::to_vec(&[source]).expect("source"))
            .expect("private source config");
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).expect("private");
        connector_env.insert("ORANGE_S3_SOURCES", file);
    }
    let mut binary = std::env::var_os("ORANGE_USER_API_BINARY").expect("actual API");
    if let Some(path) = std::env::var_os("ORANGE_MODEL_REPOSITORY_FIXTURE") {
        assert!(
            connector_env.is_empty(),
            "One connector provider per acceptance"
        );
        let mut fixture: serde_json::Value =
            serde_json::from_slice(&std::fs::read(path).expect("loopback provider configuration"))
                .expect("fixture JSON");
        fixture["owner_id"] = serde_json::json!(c.f.owner);
        let config = config_root.path().join("repository-listing.json");
        std::fs::write(&config, serde_json::to_vec(&fixture).expect("fixture"))
            .expect("write private fixture");
        std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).expect("private");
        connector_env.insert("ORANGE_REPOSITORY_SOURCES", config);
        binary = std::env::var_os("ORANGE_TEST_REPOSITORY_API").expect("qualification process");
    }
    if let Some(path) = std::env::var_os("ORANGE_MODEL_DOCUMENT_FIXTURE") {
        assert!(connector_env.is_empty(), "One source fixture per test");
        let mut fixture: serde_json::Value =
            serde_json::from_slice(&std::fs::read(path).expect("document fixture"))
                .expect("fixture JSON");
        fixture["owner_id"] = serde_json::json!(c.f.owner);
        let var = match fixture["provider"].as_str() {
            Some("notion") => "ORANGE_NOTION_SOURCES",
            Some("confluence") => "ORANGE_CONFLUENCE_SOURCES",
            _ => panic!("unexpected document provider"),
        };
        let config = config_root.path().join("document-source.json");
        std::fs::write(&config, serde_json::to_vec(&fixture).expect("fixture"))
            .expect("fixture write");
        std::fs::set_permissions(&config, std::fs::Permissions::from_mode(0o600)).expect("private");
        connector_env.insert(var, config);
        binary =
            std::env::var_os("ORANGE_TEST_DOCUMENT_API").expect("document qualification process");
    }
    let privacy = std::env::var_os("ORANGE_TEST_PRIVACY_EGRESS").is_some();
    let mut env = std::collections::BTreeMap::new();
    if privacy {
        env.insert("ORANGE_METRICS_BIND", "127.0.0.1:0");
        env.insert("ORANGE_DIAGNOSTIC_LOG", "on");
    }
    let mut api = Command::new(binary)
        .env_clear()
        .envs(connector_env)
        .envs(env)
        .env("ORANGE_ENV", "development")
        .env(
            "DATABASE_URL",
            std::env::var("ORANGE_TEST_DATABASE_URL").expect("DB"),
        )
        .env("ORANGE_USER_CONFIG_FILE", &identity_config)
        .env("ORANGE_USER_BIND", "127.0.0.1:0")
        .env("ORANGE_ARTIFACT_ROOT", &c.f.root)
        .env("ORANGE_ARTIFACT_BYTE_LIMIT", "1048576")
        .env("ORANGE_ARTIFACT_RECORD_LIMIT", "100")
        .env("ORANGE_WORKER_GATEWAY_CONFIG", &gateway_config)
        .env("ORANGE_WORKER_GATEWAY_BIND", "127.0.0.1:0")
        .env("ORANGE_METER_CONFIG", &meter_config)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .expect("API/counter process");
    let mut logs = BufReader::new(api.stderr.take().expect("diagnostics")).lines();
    let (http, grpc, observer) = tokio::time::timeout(Duration::from_secs(35), async {
        let mut http = None;
        let mut grpc = None;
        let mut observer = None;
        loop {
            let line = logs.next_line().await.expect("read").expect("live API");
            if let Some(v) = line.strip_prefix("Development User API listening on ") {
                http = Some(
                    v.split(';')
                        .next()
                        .expect("address")
                        .parse::<std::net::SocketAddr>()
                        .expect("address"),
                );
            }
            if let Some(v) = line.strip_prefix("Development output Gateway listening on ") {
                grpc = Some(v.parse::<std::net::SocketAddr>().expect("address"));
            }
            if let Some(v) = line.strip_prefix("Local user HTTP metrics listening on ") {
                observer = Some(v.parse::<std::net::SocketAddr>().expect("metrics address"));
            }
            if let (Some(h), Some(g)) = (http, grpc)
                && (!privacy || observer.is_some())
            {
                break (h, g, observer);
            }
        }
    })
    .await
    .expect("actual listeners");
    let mut value: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&worker_config).expect("worker config"))
            .expect("JSON");
    value["endpoint"] = serde_json::json!(format!("https://{grpc}/"));
    std::fs::write(&worker_config, serde_json::to_vec(&value).expect("JSON")).expect("endpoint");
    let secrets = ["x-csrf-token", "cookie"]
        .into_iter()
        .map(|header| {
            c.f.headers
                .get(header)
                .expect("synthetic fixture header")
                .to_str()
                .expect("fixture ASCII")
                .trim_start_matches("__Host-orange-user=")
                .to_owned()
        })
        .collect::<Vec<_>>();
    assert!(secrets.iter().all(|s| s.len() >= 32));
    let log_reader = if privacy {
        Some(tokio::spawn(privacy_observations::observe_logs(
            logs,
            secrets.clone(),
        )))
    } else {
        None
    };
    let (mut worker, mut events) = host::start(&worker_config);
    host::event(&mut events, "ready").await;

    let admission_test = std::env::var_os("ORANGE_TEST_BROWSER_JOB_LIMIT").is_some();
    let quota_owner = team
        .as_ref()
        .map_or(c.f.owner.as_str(), |t| t.owner.as_str());
    let initial = if admission_test {
        let original: Option<i32> =
            sqlx::query_scalar("SELECT limit_override FROM job_admission_owners WHERE owner_id=$1")
                .bind(quota_owner)
                .fetch_one(c.f.d.store.pool())
                .await
                .expect("original cap");
        let facts:(i64,i64,i64)=sqlx::query_as("SELECT q.open_jobs,w.reserved_gift,(SELECT count(*) FROM ledger_transactions t
            WHERE t.owner_id=q.owner_id AND t.business_key LIKE 'reserve:%') FROM job_admission_owners q JOIN wallets w USING(owner_id) WHERE q.owner_id=$1")
            .bind(quota_owner).fetch_one(c.f.d.store.pool()).await.expect("before refused admission");
        sqlx::query("UPDATE job_admission_owners SET limit_override=0 WHERE owner_id=$1")
            .bind(quota_owner)
            .execute(c.f.d.store.pool())
            .await
            .expect("pause new admissions");
        Some((original, facts))
    } else {
        None
    };
    let fixture = config_root.path().join("browser.json");
    std::fs::write(&fixture,serde_json::to_vec(&serde_json::json!({"admission_test":admission_test,"api":format!("http://{http}/"),"origin":user_origin,"cookie":c.f.headers.get("cookie").expect("cookie fixture").to_str().expect("cookie"),"user":c.f.user,"owner":c.f.owner,"budget":c.budget,"price":c.price,"placement_region":placement_region,"team":team.as_ref().map(|t|serde_json::json!({"owner":t.owner,"budget":t.budget}))})).expect("JSON")).expect("fixture");
    std::fs::set_permissions(&fixture, std::fs::Permissions::from_mode(0o600)).expect("private");
    let static_site = std::env::var_os("ORANGE_WEB_COMPUTE_STATIC_SITE");
    assert!(
        static_site.is_none() || privacy,
        "installed site selector requires the isolated privacy run"
    );
    let mut browser = Command::new(std::env::var("ORANGE_WEB_NODE_BINARY").expect("pinned Node"))
        .arg(std::env::var("ORANGE_WEB_COMPUTE_DRIVER").expect("explicit Web driver"))
        .arg(&fixture)
        .env_clear()
        .envs(static_site.map(|path| ("ORANGE_WEB_COMPUTE_STATIC_SITE", path)))
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .expect("owned actual browser driver");
    if let Some((cap, before)) = initial {
        tokio::time::timeout(Duration::from_secs(100), async {
            while !config_root.path().join("admission-denied").is_file() {
                assert!(
                    browser.try_wait().expect("browser status").is_none(),
                    "browser exited before quota refusal"
                );
                tokio::time::sleep(Duration::from_millis(60)).await;
            }
        })
        .await
        .expect("browser saw authoritative refusal");
        let after:(i64,i64,i64)=sqlx::query_as("SELECT q.open_jobs,w.reserved_gift,(SELECT count(*) FROM ledger_transactions t
            WHERE t.owner_id=q.owner_id AND t.business_key LIKE 'reserve:%') FROM job_admission_owners q JOIN wallets w USING(owner_id) WHERE q.owner_id=$1")
            .bind(quota_owner).fetch_one(c.f.d.store.pool()).await.expect("after refused admission");
        assert_eq!(before, after);
        sqlx::query("UPDATE job_admission_owners SET limit_override=$2 WHERE owner_id=$1")
            .bind(quota_owner)
            .bind(cap)
            .execute(c.f.d.store.pool())
            .await
            .expect("restore previous cap");
        std::fs::write(config_root.path().join("admission-open"), "ready").expect("notify browser");
    }
    let status = tokio::time::timeout(Duration::from_secs(120), browser.wait())
        .await
        .expect("browser bound")
        .expect("browser exit");
    let evidence = PathBuf::from(
        std::env::var("ORANGE_WEB_COMPUTE_EVIDENCE_DIR").expect("private evidence directory"),
    );
    for name in [
        "browser-error.txt",
        "browser-failed.png",
        "browser-model-result.png",
        "browser-result.json",
        "browser-input.json",
        "browser-output.json",
    ] {
        let file = config_root.path().join(name);
        if file.is_file() {
            std::fs::copy(file, evidence.join(name))
                .expect("preserve generated-test evidence only");
        }
    }
    if !status.success() {
        let mut diagnostic = String::new();
        tokio::io::AsyncReadExt::read_to_string(
            &mut browser.stderr.take().expect("driver diagnostic"),
            &mut diagnostic,
        )
        .await
        .expect("read diagnostic");
        eprintln!("Actual browser driver failed: {diagnostic}");
        if worker.try_wait().expect("owned worker").is_none() {
            host::terminate(&mut worker).await;
        }
        if api.try_wait().expect("owned API").is_none() {
            let pid = rustix::process::Pid::from_raw(api.id().expect("owned unreaped API") as i32)
                .expect("pid");
            rustix::process::kill_process(pid, rustix::process::Signal::INT)
                .expect("owned API stop");
            match tokio::time::timeout(Duration::from_secs(20), api.wait()).await {
                Ok(Ok(status)) if status.success() => {}
                result => eprintln!(
                    "Owned API cleanup was not confirmed after browser failure: {result:?}"
                ),
            }
        }
        panic!(
            "Actual browser acceptance failed; original diagnostic and private screenshot retained"
        );
    }
    let observation: serde_json::Value = serde_json::from_slice(
        &std::fs::read(config_root.path().join("browser-result.json"))
            .expect("observed browser result"),
    )
    .expect("JSON");
    let job = observation["job_id"].as_str().expect("job");
    assert_eq!(observation["content_denied_after_deletion"], true);
    assert_eq!(observation["late_withdrawal_preserved"], true);
    let prevented = observation["prevented_invocation"]
        .as_str()
        .expect("prevented original Invocation");
    let prevented_jobs: i64 =
        sqlx::query_scalar("SELECT count(*) FROM jobs WHERE owner_id=$1 AND invocation_id=$2")
            .bind(payer)
            .bind(prevented)
            .fetch_one(c.f.d.store.pool())
            .await
            .expect("no accepted stopped Job");
    assert_eq!(prevented_jobs, 0);
    let barrier: String = sqlx::query_scalar(
        "SELECT receipt_id FROM invocation_withdrawals WHERE owner_id=$1 AND user_id=$2 AND invocation_id=$3",
    )
    .bind(payer)
    .bind(&c.f.user)
    .bind(prevented)
    .fetch_one(c.f.d.store.pool())
    .await
    .expect("actual prevention receipt");
    assert_eq!(observation["withdrawal_receipt"], barrier);
    let stopped = host::event(&mut events, "execution_stopped").await;
    assert_eq!(stopped["cleanup_confirmed"], true);
    let stream_timing = stopped.get("stream_timing");
    if timed {
        let timing = stream_timing.expect("requested timing");
        let first = timing["first_visible_text_us"]
            .as_u64()
            .expect("first visible text");
        let complete = timing["complete_us"].as_u64().expect("complete stream");
        assert!(first > 0 && first <= complete);
        assert_eq!(timing.as_object().expect("timing fields").len(), 2);
    } else {
        assert!(
            stream_timing.is_none(),
            "default lifecycle event gained an optional diagnostic"
        );
    }
    host::event(&mut events, "cloud_cleanup_confirmed").await;
    let result = c.f.d.store.job(payer, job).await.expect("actual Job");
    assert_eq!(result.execution_state, "succeeded");
    assert_eq!(result.settlement_state, "settled");
    assert!(result.charge.expect("actual charge").0.units() > 0);
    let phase: String =
        sqlx::query_scalar("SELECT state FROM worker_execution_attempts WHERE job_id=$1")
            .bind(job)
            .fetch_one(c.f.d.store.pool())
            .await
            .expect("resource");
    assert_eq!(phase, "closed");
    let input: orange_protocol::model::GenerateRequest = serde_json::from_slice(
        &std::fs::read(config_root.path().join("browser-input.json"))
            .expect("actual previously authorized fixture bytes"),
    )
    .expect("input");
    let bytes = std::fs::read(config_root.path().join("browser-output.json"))
        .expect("actual committed fixture bytes");
    let output: orange_protocol::model::ResponseCandidate =
        serde_json::from_slice(&bytes).expect("output");
    assert_eq!(input.invocation_id, result.invocation_id);
    assert_eq!(input.max_output_tokens, 32);
    assert!(!output.text.trim().is_empty());
    assert_eq!(
        hex::encode(Sha256::digest(&bytes)),
        observation["output_sha256"].as_str().expect("hash")
    );
    let oracle = TrustedMeter::launch(c._meter_root.path(), profile())
        .await
        .expect("independent actual oracle");
    let expected_input = oracle.input(input.clone()).await.expect("input units");
    let expected_output = oracle
        .output(input, output, 32)
        .await
        .expect("output units");
    oracle.shutdown().await.expect("oracle exit");
    let units: (i64, i64) =
        sqlx::query_as("SELECT input_units,output_units FROM job_usage_facts WHERE job_id=$1")
            .bind(job)
            .fetch_one(c.f.d.store.pool())
            .await
            .expect("usage facts");
    assert_eq!(
        units,
        (
            expected_input.units() as i64,
            expected_output.units() as i64
        )
    );
    let (quote_id,max,rate,charged,platform,provider):(String,i64,i32,i64,i64,i64)=sqlx::query_as(
        "SELECT q.quote_id,q.max_amount,m.fee_bps,s.charge,s.platform_fee,s.provider_pending FROM jobs j
         JOIN quotes q USING(quote_id) JOIN quote_metering m ON m.quote_id=q.quote_id
         JOIN job_settlements s USING(job_id) WHERE j.job_id=$1 AND j.owner_id=$2")
        .bind(job).bind(payer).fetch_one(c.f.d.store.pool()).await.expect("original terms and committed allocation");
    let fee_at = |amount: i64| (i128::from(amount) * i128::from(rate) / 10000) as i64;
    if let Some(region) = placement_region {
        assert_eq!(observation["placement_verified"], true);
        assert_eq!(observation["fresh_placement_receipt"], true);
        let recorded:(String,String,i64,i64)=sqlx::query_as("SELECT placement_region,placement_model,placement_ceiling,
            (SELECT count(*) FROM live_text_job_locations WHERE job_id=$2) FROM quote_execution_plans WHERE quote_id=$1")
            .bind(&quote_id).bind(job).fetch_one(c.f.d.store.pool()).await.expect("immutable placement fact");
        assert_eq!(
            recorded,
            (region.clone(), c.f.request.model_version.clone(), 1000, 0)
        );
        std::fs::write(evidence.join("bound-placement.json"),serde_json::to_vec(&serde_json::json!({"region":region,"cap":recorded.2,
            "quoted_max":max,"actual_charge":charged,"pins_after_cleanup":recorded.3,"browser_recovered_original":true,"fresh_client_receipt":true})).expect("receipt")).expect("save placement receipt");
    }
    if admission_test {
        assert_eq!(observation["admission_key_reused"], true);
        println!(
            "admission_browser: refused_holds=0 same_request=true explicit_reapproval=true actual_charge={charged}"
        );
    }
    assert_eq!(observation["fee_quote_id"], quote_id);
    assert_eq!(observation["maximum_platform_fee"], fee_at(max).to_string());
    assert_eq!(
        observation["maximum_provider_share"],
        (max - fee_at(max)).to_string()
    );
    assert_eq!(observation["fee_bps"], rate);
    assert!(charged > 0 && charged <= max);
    assert_eq!(platform, fee_at(charged));
    assert_eq!(provider, charged - platform);
    assert!(platform <= fee_at(max) && provider <= max - fee_at(max));
    println!(
        "PASS browser quote components bound the single actual settlement on the original price terms"
    );
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM job_settlements WHERE job_id=$1")
        .bind(job)
        .fetch_one(c.f.d.store.pool())
        .await
        .expect("one settlement");
    assert_eq!(count, 1);
    let balance:i64=sqlx::query_scalar("SELECT sum(e.amount)::bigint FROM ledger_entries e JOIN job_settlements s USING(transaction_id) WHERE s.job_id=$1").bind(job).fetch_one(c.f.d.store.pool()).await.expect("balanced ledger");
    assert_eq!(balance, 0);
    if let Some(team) = &team {
        let settlement = team
            .verify(
                c.f.d.store.pool(),
                &c.f.owner,
                job,
                result.charge.expect("settled charge").0.units(),
            )
            .await;
        std::fs::write(
            evidence.join("team-text-settlement.json"),
            serde_json::to_vec_pretty(&settlement).expect("settlement JSON"),
        )
        .expect("actual fixture settlement record");
        assert_eq!(observation["team_budget_recovery"], true);
    }
    if let Ok(driver) = std::env::var("ORANGE_CLOUD_MODEL_BROWSER") {
        let ctx = hosted::Setup {
            pool: c.f.d.store.pool(),
            object_root: &c.f.root,
            api: http,
            user: &c.f.user,
            owner: &c.f.owner,
            budget: &c.budget,
            price: &c.price,
            cookie: c
                .f
                .headers
                .get("cookie")
                .expect("private test session")
                .to_str()
                .expect("fixture cookie"),
        };
        hosted::exercise(ctx, &driver).await;
        host::event(&mut events, "cloud_cleanup_confirmed").await;
    }
    if let Some(address) = observer {
        privacy_observations::verify_metrics(address, &secrets).await;
        let capture = &observation["privacy_capture"];
        assert_eq!(capture["positiveControl"], true);
        assert_eq!(capture["blockedDestinations"], 0);
        assert_eq!(capture["canaryMatches"], 0);
        assert!(capture["requests"].as_u64().is_some_and(|n| n > 0));
        assert!(capture["bodyBytes"].as_u64().is_some_and(|n| n > 0));
        let mut private_terms = secrets.clone();
        private_terms.extend(privacy_observations::CONTENT.into_iter().map(str::to_owned));
        let rows:(i64,i64)=sqlx::query_as("SELECT count(*),count(*) FILTER(WHERE
             EXISTS(SELECT FROM unnest($2::text[]) v WHERE strpos(o.payload,v)>0)) FROM outbox o WHERE o.owner_id=$1")
            .bind(payer).bind(private_terms)
            .fetch_one(c.f.d.store.pool()).await.expect("operational events");
        assert!(
            rows.0 > 0 && rows.1 == 0,
            "routine outbox must contain events but no private canary"
        );
    }
    host::terminate(&mut worker).await;
    host::stopped(worker_root.path());
    assert!(api.try_wait().expect("owned API").is_none());
    let pid =
        rustix::process::Pid::from_raw(api.id().expect("owned unreaped API") as i32).expect("pid");
    rustix::process::kill_process(pid, rustix::process::Signal::INT).expect("owned shutdown");
    assert!(
        tokio::time::timeout(Duration::from_secs(20), api.wait())
            .await
            .expect("API drain")
            .expect("API exit")
            .success()
    );
    let state: serde_json::Value = serde_json::from_slice(
        &std::fs::read(meter_root.path().join("process.json")).expect("counter stop receipt"),
    )
    .expect("JSON");
    assert_eq!(state["phase"], "stopped");
    if let Some(reader) = log_reader {
        let counts = tokio::time::timeout(Duration::from_secs(8), reader)
            .await
            .expect("API diagnostic EOF")
            .expect("diagnostics checked");
        assert!(
            counts.http > 0 && counts.assignments > 0,
            "diagnostics must observe both real HTTP and assignment"
        );
        use orange_control_plane::diagnostics::link;
        let (attempt,reservation,settlement):(String,String,String)=sqlx::query_as(
            "SELECT a.attempt_id,r.transaction_id,s.transaction_id FROM jobs j
             JOIN worker_execution_attempts a USING(job_id) JOIN job_settlements s USING(job_id)
             JOIN ledger_transactions r ON r.owner_id=j.owner_id AND r.business_key='reserve:'||j.job_id
             JOIN ledger_transactions p ON p.transaction_id=s.transaction_id AND p.owner_id=j.owner_id
             WHERE j.job_id=$1 AND j.owner_id=$2 AND j.settlement_state='settled'"
        ).bind(job).bind(payer).fetch_one(c.f.d.store.pool()).await.expect("reservation and settlement facts");
        let job_link = link("job", job);
        assert_ne!(reservation, settlement);
        assert!(counts.job_links.contains(&job_link));
        assert!(counts.assignment_links.contains(&(
            job_link,
            link("attempt", &attempt),
            link("ledger_transaction", &reservation)
        )));
        let receipt = serde_json::json!({"browser":observation["privacy_capture"],"http_events":counts.http,
            "assignment_events":counts.assignments,"reserve_and_settlement_facts_joined":true,"stream_timing":stream_timing,"metrics_checked":true,"outbox_checked":true});
        std::fs::write(
            evidence.join("privacy-boundaries.json"),
            serde_json::to_vec(&receipt).expect("JSON"),
        )
        .expect("counter-only receipt");
        println!(
            "PASS scoped browser egress, live structured diagnostics, metrics and nonempty outbox contained no private fixture markers"
        );
    }
}
