//! End-to-end development fixture. No installed worker is replaced.
//! The model, backend hashes and scratch-only TLS identity are fixed.
use super::*;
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
    let (c, gateway, connection, _node, _journal, token, _) = trial_fixture().await;
    connection.close();
    let pool = c.f.d.store.pool();
    let profile_id = Uuid::new_v4().to_string();
    let driver = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../scripts/personal_gpu_trial.py");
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
    BufReader::new(remote.0.stdout.take().expect("review pipe"))
        .read_line(&mut line)
        .expect("profile");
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
    operator(&["start"]);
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
    let (k, req) = selected(&c, &token, true).await;
    let approval = approve_selection(&c, &token, &k, &req).await;
    let (status, response) = call(&c, &token, "submit", Some(&k), &approval).await;
    assert_eq!(status, 200, "{response}");
    let job = response["job_id"].as_str().expect("original job");
    // Child::wait closes a piped stdin before waiting. Keep the liveness
    // pipe open until the isolated remote worker has confirmed cleanup.
    let ownership = remote.0.stdin.take().expect("keep operator present");
    let out = remote.0.wait().expect("contributor completion");
    drop(ownership);
    assert!(out.success(), "worker result not confirmed, never replay");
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
    assert_eq!(
        call(&c, &token, "submit", Some(&k), &approval).await.1["job_id"],
        job
    );
    let m = evidence.recovery;
    gateway.stop().await;
    println!(
        "PERSONAL_GPU orders=1 attempts=1 charge={} verified=true cpu_receipts=0 gpu_receipts=1 before={} lowest={} after={} remaining=0",
        row.3, m.before_mib, m.lowest_free_mib, m.after_mib
    );
}
