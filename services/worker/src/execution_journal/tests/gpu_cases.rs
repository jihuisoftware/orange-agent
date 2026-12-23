use super::*;
use orange_protocol::gpu_cleanup::{GpuCleanupEvidence, GpuPolicy, GpuProfile};

type TestResult<T = ()> = Result<T, Box<dyn std::error::Error>>;
fn begin(path: &Path) -> TestResult<(ExecutionJournal, GpuProfile, Residency, GpuCleanupEvidence)> {
    let p = GpuProfile {
        policy: GpuPolicy {
            uuid: "GPU-aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa".into(),
            minimum_free_mib: 4096,
            maximum_model_mib: 3072,
            reserve_mib: 1024,
        },
        executable_sha256: "f".repeat(64),
        model_sha256: "a".repeat(64),
        model_version: "model".into(),
        model_bytes: 1234,
        startup_timeout_ms: 120000,
        context_tokens: 4096,
    };
    let mut j = ExecutionJournal::open(path, "node".into()).expect("journal");
    j.bind(&identity(1)).expect("bind");
    let mut a = assignment();
    a.execution_profile_digest = p.digest().expect("valid fixture digest");
    a.input_artifact_ids.push("artifact".into());
    a.input_artifacts.push(worker::InputArtifact {
        artifact_id: "artifact".into(),
        version_id: "version".into(),
        sha256: "b".repeat(64),
        size_bytes: 128,
        media_type: "application/json".into(),
    });
    a.payload_digest = assignment_digest(&a).expect("valid assignment");
    let grant = Grant {
        device_id: p.policy.uuid.clone(),
        grant_id: format!("grant-{}", uuid::Uuid::new_v4()),
        ..grant()
    };
    j.receive(&identity(1), &a)?;
    j.reserve(&identity(1), "command", &grant)?;
    let ack = j.send_ack(&identity(1), "command")?;
    j.claim_start(&identity(1), "command", &start(&ack))?;
    j.running("command")?;
    j.begin_cpu(
        &identity(1),
        "command",
        "instance",
        &a.request_projection_digest,
        &a.execution_profile_digest,
    )?;
    let v = Residency {
        command: "command".into(),
        instance: "instance".into(),
        grant,
        scope: "e".repeat(64),
        pid: 42,
        total: 16384,
        before: 15500,
        lowest: 14000,
    };
    let mut e: GpuCleanupEvidence = serde_json::from_value(serde_json::json!({"schema_version":1,
        "profile":p,"grant":v.grant,"recovery":v.memory(15500),"local_cleanup_digest":"",
        "process":{"instance_id":"instance","pid":42,"phase":"stopped","cpu_only":false,
          "executable_sha256":p.executable_sha256,"model_sha256":p.model_sha256,"model_version":"model","exit_code":0}}))?;
    e.local_cleanup_digest = e.digest().expect("valid fixture digest");
    Ok((j, p, v, e))
}

#[test]
fn restart_between_physical_release_and_receipt_never_replays() -> TestResult {
    let tmp = private();
    let path = tmp.path().join("worker.sqlite");
    let (mut j, p, v, e) = begin(&path)?;
    j.observe_gpu(&v, &p).expect("first observation");
    j.cpu_phase("command", "generating")?;
    assert!(j.clear_gpu("command", &v.grant).is_err());
    j.connection.execute_batch("CREATE TEMP TRIGGER reject_cleanup BEFORE INSERT ON cpu_cleanup_facts BEGIN SELECT RAISE(ABORT,'lost storage'); END;")?;
    assert!(
        j.finish_gpu(
            "command",
            &e,
            "computed_unsubmitted",
            Some(&"8".repeat(64)),
            None
        )
        .is_err()
    );
    assert!(j.pending_cleanups()?.is_empty());
    assert!(j.pending_gpu(&p)?.expect("pending residency").1.is_none());
    drop(j);
    let mut j = ExecutionJournal::open(&path, "node".into())?;
    assert_eq!(
        j.record("command")?.expect("saved command").state,
        "unknown"
    );
    assert!(
        j.finish_gpu(
            "command",
            &e,
            "computed_unsubmitted",
            Some(&"8".repeat(64)),
            None
        )
        .is_err()
    );
    let (observed, prior) = j.pending_gpu(&p)?.expect("pending residency");
    assert!(prior.is_none() && observed.matches(&e));
    j.finish_gpu(
        "command",
        &e,
        "authority_lost",
        None,
        Some("OWNER_RESTARTED"),
    )?;
    assert!(
        j.finish_gpu("command", &e, "authority_lost", None, None)
            .is_err()
    );
    assert_eq!(j.pending_cleanups()?, ["command"]);
    drop(j);
    let mut j = ExecutionJournal::open(&path, "node".into())?;
    let (_, original) = j.pending_gpu(&p)?.expect("pending residency");
    assert_eq!(
        original.expect("retained receipt").local_cleanup_digest,
        e.local_cleanup_digest
    );
    j.clear_gpu("command", &v.grant)?;
    assert!(j.pending_gpu(&p)?.is_none());
    assert!(j.unresolved_outputs()?.is_empty());
    j.bind(&identity(2))?;
    assert!(j.send_ack(&identity(2), "command").is_err());
    let request = j.cleanup_request("command", "session-2")?;
    assert_eq!(request.outcome, "authority_lost");
    assert_eq!(
        request
            .accepted
            .as_ref()
            .expect("original acknowledgement")
            .broker_grant_id,
        v.grant.grant_id
    );
    drop(j);
    let mut j = ExecutionJournal::open(&path, "node".into())?;
    j.bind(&identity(3))?;
    let again = j.cleanup_request("command", "session-3")?;
    assert_eq!(again.request_digest, request.request_digest);
    assert_eq!(again.evidence_json, request.evidence_json);
    Ok(())
}
#[test]
fn changed_engine_and_replaced_grant_cannot_finalize_an_observation() -> TestResult {
    let tmp = private();
    let (mut j, p, v, mut e) = begin(&tmp.path().join("worker.sqlite"))?;
    j.observe_gpu(&v, &p)?;
    for updated in [
        Residency {
            pid: 43,
            ..v.clone()
        },
        Residency {
            scope: "7".repeat(64),
            ..v.clone()
        },
        Residency {
            instance: "different".into(),
            ..v.clone()
        },
        Residency {
            lowest: 15000,
            ..v.clone()
        },
    ] {
        assert!(j.observe_gpu(&updated, &p).is_err());
    }
    let mut other = p.clone();
    other.policy.reserve_mib -= 1;
    assert!(j.pending_gpu(&other).is_err());
    e.grant.slot_generation += 1;
    e.local_cleanup_digest = e.digest().expect("valid fixture digest");
    assert!(j.finish_gpu("command", &e, "failed", None, None).is_err());
    assert!(j.pending_cleanups()?.is_empty());
    assert!(j.pending_gpu(&p)?.expect("pending residency").1.is_none());
    Ok(())
}
