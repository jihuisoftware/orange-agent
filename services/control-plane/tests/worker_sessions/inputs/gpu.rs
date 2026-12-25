//! End-to-end development fixture. No installed worker is replaced.
//! The model, backend hashes and scratch-only TLS identity are fixed.
use super::*;

#[path = "gpu_market.rs"]
mod market;
use orange_protocol::gpu_cleanup::{GpuCleanupEvidence, GpuProfile};
use std::{
    io::{BufRead, BufReader, Write},
    process::{Child, Command, Stdio},
};

struct Remote(Child);
impl Drop for Remote {
    fn drop(&mut self) {
        drop(self.0.stdin.take());
        let _ = self.0.wait();
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn one_gpu_order() {
    let voucher = std::env::var_os("ORANGE_TEST_GPU_VOUCHER").is_some();
    if voucher {
        first_order::init_usd().await.pool().close().await;
    }
    let (mut c, gateway, connection, _node, _journal, token, _) = trial_fixture().await;
    connection.close();
    let settle = first_order::settling();
    if settle {
        first_order::fresh_buyer(&mut c).await;
    }
    let voucher_order = if voucher {
        assert!(!settle);
        first_order::provision_buyer(&mut c, false).await;
        operator(&["start", "--sandbox-funds"]);
        Some(first_order::redeem_and_budget(&mut c, "purchased", "590000").await)
    } else {
        None
    };
    let token = voucher_order
        .as_ref()
        .map(|(_, token)| token.clone())
        .unwrap_or(token);
    let pool = c.f.d.store.pool();
    let profile_id = Uuid::new_v4().to_string();
    let driver = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../server/scripts/personal_gpu_trial.py");
    let mut remote = Remote(
        Command::new(std::env::var_os("ORANGE_TEST_PYTHON").expect("fixture Python"))
            .arg("-I")
            .arg(driver)
            .arg(gateway.port.to_string())
            .arg(&c.f.d.node)
            .arg(&profile_id)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .expect("operator-controlled Linux client"),
    );
    let mut line = String::new();
    let mut channel = BufReader::new(remote.0.stdout.take().expect("review pipe"));
    channel.read_line(&mut line).expect("profile");
    let receipt: Value = serde_json::from_str(&line).expect("pinned worker review");
    assert_eq!(receipt["node_id"], c.f.d.node);
    assert_eq!(receipt["execution_profile_id"], profile_id);
    let profile: GpuProfile =
        serde_json::from_value(receipt["profile"].clone()).expect("strict review");
    let pin = super::profile();
    assert_eq!(profile.model_sha256, pin.model_sha256);
    assert_eq!(profile.model_bytes, pin.model_bytes);
    assert_eq!(profile.model_version, pin.model_version);
    assert_eq!(profile.context_tokens, pin.context_tokens);
    assert_eq!(
        profile.executable_sha256,
        "cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47"
    );
    assert_eq!(
        (
            profile.policy.minimum_free_mib,
            profile.policy.maximum_model_mib,
            profile.policy.reserve_mib
        ),
        (4096, 3072, 1024)
    );
    assert_eq!(profile.startup_timeout_ms, 120000);
    let digest = profile.digest().expect("valid profile");
    let caps = profile.capabilities().expect("one GPU");
    assert_eq!(receipt["execution_profile_digest"], digest);
    assert_eq!(receipt["capabilities_digest"], caps);
    let mut tx = pool.begin().await.expect("approval");
    // These test-only review pins live in the disposable database and are
    // never accepted as production registry certification.
    sqlx::query("WITH fixture AS (INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
       VALUES($1,$2,$3,$4) RETURNING execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
       INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest) SELECT * FROM fixture")
       .bind(&profile_id).bind(&profile.model_version).bind(&profile.model_sha256).bind(&digest)
       .execute(&mut *tx).await.expect("fixture profile");
    sqlx::query("INSERT INTO personal_gpu_boards(node_id,owner_id,board) VALUES($1,$2,$3)")
        .bind(&c.f.d.node)
        .bind(&c.f.d.owner)
        .bind(&profile.policy.uuid)
        .execute(&mut *tx)
        .await
        .expect("fixture board");
    sqlx::query("INSERT INTO reviewed_gpu_profiles(execution_profile_id,node_id,profile,meter_profile_digest,capabilities_digest,context_tokens) VALUES($1,$2,$3,$4,$5,$6)")
        .bind(&profile_id).bind(&c.f.d.node).bind(sqlx::types::Json(&profile)).bind(&c.meter.descriptor().profile_digest)
        .bind(&caps).bind(profile.context_tokens as i32).execute(&mut *tx).await.expect("fixture meter");
    let version = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO text_prices(price_version,node_id,execution_profile_id,meter_profile_digest,input_price,output_price,output_limit,fee_bps)
        SELECT $1,node_id,$2,meter_profile_digest,input_price,output_price,output_limit,fee_bps FROM text_prices WHERE price_version=$3")
        .bind(&version).bind(&profile_id).bind(&c.price).execute(&mut *tx).await.expect("fixture price");
    tx.commit().await.expect("review");
    if !voucher {
        operator(if settle {
            &["start", "--sandbox-funds"]
        } else {
            &["start"]
        });
    }
    let market_trial = std::env::var("ORANGE_TEST_GPU_MARKET").ok();
    if market_trial.is_none() && !settle {
        operator(&[
            "list-node",
            "--provider",
            &c.f.d.owner,
            "--node",
            &c.f.d.node,
            "--price-version",
            &version,
            "--max-jobs",
            "1",
            "--max-credits",
            "1000",
            "--hours",
            "1",
        ]);
    }
    let live = || async {
        sqlx::query_scalar::<_, bool>(
            "SELECT personal_gpu_live($1,$2,$3) AND personal_gate_allows($1,clock_timestamp())",
        )
        .bind(&c.f.d.node)
        .bind(&profile_id)
        .bind(&c.meter.descriptor().profile_digest)
        .fetch_one(pool)
        .await
        .expect("fresh admission")
    };
    assert!(
        !live().await,
        "CPU or disconnected client cannot advertise a GPU"
    );
    remote
        .0
        .stdin
        .as_mut()
        .expect("arm")
        .write_all(b"run\n")
        .expect("one manual start");
    line.clear();
    channel.read_line(&mut line).expect("fixture readiness");
    assert_eq!(line.trim(), "armed");
    tokio::time::timeout(Duration::from_secs(36), async {
        while !live().await {
            assert!(
                remote.0.try_wait().expect("worker").is_none(),
                "GPU unavailable"
            );
            tokio::time::sleep(Duration::from_millis(200)).await;
        }
    })
    .await
    .expect("mTLS contribution heartbeat");
    let purchase = if settle {
        Some(first_order::Purchase::submit(&c, &gateway).await)
    } else {
        None
    };
    let (response, replay, race) = if let Some(p) = &purchase {
        (json!({"job_id":p.job}), None, None)
    } else if let Some(mode) = market_trial {
        assert!(matches!(mode.as_str(), "race" | "public-first"));
        let outcome = market::compete(&c, &token, &version, mode == "public-first").await;
        (
            outcome.accepted.reply.1.clone(),
            Some((
                outcome.token.clone(),
                outcome.accepted.key.clone(),
                outcome.accepted.approved.clone(),
            )),
            Some(outcome),
        )
    } else {
        let (k, req) = selected(&c, &token, true).await;
        let approval = approve_selection(&c, &token, &k, &req).await;
        let (status, response) = call(&c, &token, "submit", Some(&k), &approval).await;
        assert_eq!(status, 200, "{response}");
        (response, Some((token, k, approval)), None)
    };
    let job = response["job_id"].as_str().expect("original job");
    // Child::wait closes a piped stdin before waiting. Keep the liveness
    // pipe open until the isolated remote worker has confirmed cleanup.
    let ownership = remote.0.stdin.take().expect("keep operator present");
    let contention = std::env::var("ORANGE_TEST_GPU_CONTENTION").as_deref() == Ok("1");
    if contention {
        tokio::time::timeout(Duration::from_secs(35),async {
            loop {
                let waiting:bool=sqlx::query_scalar(
                    "SELECT EXISTS(SELECT FROM worker_execution_attempts a
                     JOIN worker_admission h ON h.node_id=a.node_id AND h.session_id=a.session_id
                     WHERE a.job_id=$1 AND a.state='rejected' AND a.rejection_receipt_id IS NOT NULL
                       AND a.broker_grant_id IS NULL AND a.start_budget_ms IS NULL
                       AND h.observation='manual_wait' AND h.observed_at>clock_timestamp()-interval '6 seconds')")
                    .bind(job).fetch_one(pool).await.expect("observed refusal");
                if waiting {break;}
                assert!(remote.0.try_wait().expect("worker").is_none(),"worker stopped after refusal");
                tokio::time::sleep(Duration::from_millis(150)).await;
            }
        }).await.expect("authenticated negative receipt and live, unarmed heartbeat");
        assert!(!live().await);
        c.f.d
            .store
            .cancel_queued(&c.f.owner, job, "cancel-gpu-refusal")
            .await
            .expect("cancel original order");
    }
    let out = remote.0.wait().expect("contributor completion");
    drop(ownership);
    assert!(out.success(), "worker result not confirmed, never replay");
    if contention {
        let row:(i64,i64,i64,i64)=sqlx::query_as(
           "SELECT h.amount,h.charge,(SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),
              w.reserved_gift+w.reserved_purchased+w.reserved_earned
            FROM jobs j JOIN personal_trial_holds h USING(job_id) JOIN wallets w ON w.owner_id=j.owner_id
            WHERE j.job_id=$1 AND j.execution_state='cancelled'
              AND NOT EXISTS(SELECT FROM job_response_commits WHERE job_id=$1)
              AND NOT EXISTS(SELECT FROM personal_selected_slots WHERE job_id=$1)
              AND NOT EXISTS(SELECT FROM worker_gpu_cleanup_receipts WHERE job_id=$1)
              AND NOT EXISTS(SELECT FROM worker_cpu_cleanup_receipts WHERE job_id=$1)
              AND NOT EXISTS(SELECT FROM provider_earning_origins WHERE job_id=$1)")
           .bind(job).fetch_one(pool).await.expect("one refusal, zero effects");
        assert!(row.0 > 0);
        assert_eq!((row.1, row.2, row.3), (0, 1, 0));
        gateway.stop().await;
        println!(
            "PERSONAL_GPU_CONTENTION refusal=1 starts=0 attempts=1 manual_wait=true held_after=0 charged=0 cancelled_release={} cleanup_receipts=0",
            row.0
        );
        return;
    }
    if std::env::var("ORANGE_TEST_GPU_RECOVERY").as_deref() == Ok("1") {
        let (evidence,returned,held,attempts,balance):(Value,i64,i64,i64,i64)=sqlx::query_as(
           "SELECT c.evidence,f.released,h.charge,(SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),
            w.reserved_gift+w.reserved_purchased+w.reserved_earned
            FROM worker_gpu_cleanup_receipts c JOIN jobs j USING(job_id)
            JOIN job_cleanup_releases f ON f.job_id=j.job_id AND f.cleanup_receipt_id=c.receipt_id
            JOIN personal_trial_holds h ON h.job_id=j.job_id JOIN wallets w ON w.owner_id=j.owner_id
            WHERE j.job_id=$1 AND j.execution_state='failed' AND j.settlement_state='settled' AND j.charge=0
              AND f.released=j.reserved AND NOT EXISTS(SELECT FROM job_response_commits WHERE job_id=$1)
              AND NOT EXISTS(SELECT FROM personal_selected_slots WHERE job_id=$1)
              AND NOT EXISTS(SELECT FROM worker_cpu_cleanup_receipts WHERE job_id=$1)
              AND NOT EXISTS(SELECT FROM provider_earning_origins WHERE job_id=$1)")
            .bind(job).fetch_one(pool).await.expect("verified original release with no uncommitted delivery");
        assert!(returned > 0);
        assert_eq!((held, attempts, balance), (0, 1, 0));
        let e = GpuCleanupEvidence::parse(&serde_json::to_vec(&evidence).expect("evidence"))
            .expect("rechecked hardware");
        assert_eq!(e.profile, profile);
        gateway.stop().await;
        println!(
            "PERSONAL_GPU_RECOVERY receipt_failure=true starts=1 restart=1 attempts=1 held_after=0 charged=0 released={returned} delivered=0 gpu_receipts=1 remaining=0"
        );
        return;
    }
    let row:(Value,String,String,i64,i64,bool)=sqlx::query_as("SELECT c.evidence,j.execution_state,j.settlement_state,r.charge,
         (SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),r.verified
         FROM worker_gpu_cleanup_receipts c JOIN jobs j USING(job_id) JOIN personal_trial_receipts r USING(job_id)
         WHERE c.job_id=$1 AND NOT EXISTS(SELECT FROM worker_cpu_cleanup_receipts WHERE job_id=$1)
         AND NOT EXISTS(SELECT FROM personal_selected_slots WHERE job_id=$1)")
        .bind(job).fetch_one(pool).await.expect("one GPU and no CPU receipt");
    assert_eq!(row.1, "succeeded");
    assert_eq!(row.2, "settled");
    assert!(row.3 > 0 && row.4 == 1 && row.5);
    let evidence = GpuCleanupEvidence::parse(&serde_json::to_vec(&row.0).expect("receipt"))
        .expect("matching release");
    assert_eq!(evidence.profile, profile);
    if let Some((token, k, approval)) = replay {
        if let Some((id, _)) = voucher_order {
            assert_eq!(approval["terms"]["fee_bps"], 500);
            first_order::verify_card_order(&c, &id, &k, job).await;
        }
        assert_eq!(
            call(&c, &token, "submit", Some(&k), &approval).await.1["job_id"],
            job
        );
    }
    if let Some(p) = purchase {
        p.finish(&c).await;
    }
    if let Some(race) = race {
        race.verify_settlement(&c, job, row.3).await;
    }
    let m = evidence.recovery;
    gateway.stop().await;
    println!(
        "PERSONAL_GPU orders=1 attempts=1 charge={} verified=true cpu_receipts=0 gpu_receipts=1 before={} lowest={} after={} remaining=0",
        row.3, m.before_mib, m.lowest_free_mib, m.after_mib
    );
}
