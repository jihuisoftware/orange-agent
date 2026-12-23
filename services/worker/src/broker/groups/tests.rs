use super::*;
use crate::gpu_topology::requirements::{Assessment, fit_fixture};
use std::sync::atomic::{AtomicUsize, Ordering};

struct Probe {
    denied: Option<String>,
    calls: AtomicUsize,
}
impl Probe {
    fn new(denied: Option<String>) -> Self {
        Self {
            denied,
            calls: AtomicUsize::new(0),
        }
    }
}
impl ResourceProbe for Probe {
    fn inspect<'a>(&'a self, c: &'a ProbeChallenge) -> ProbeFuture<'a> {
        Box::pin(async move {
            self.calls.fetch_add(1, Ordering::SeqCst);
            Ok(ProbeObservation {
                device_id: c.device_id.clone(),
                challenge_nonce: c.nonce.clone(),
                prior_grant_id: c.prior_grant.as_ref().map(|g| g.grant_id.clone()),
                all_managed_tasks_joined: true,
                all_managed_processes_exited: true,
                device_probe_available: true,
                device_healthy: self.denied.as_ref() != Some(&c.device_id),
                evidence_digest: "e".repeat(64),
            })
        })
    }
}
fn ids(n: usize) -> Vec<String> {
    (1..=n)
        .map(|i| format!("GPU-79000000-bbaa-4000-8000-{i:012}"))
        .collect()
}
fn local_owner() -> String {
    #[cfg(unix)]
    {
        format!("unix-uid-{}", rustix::process::geteuid().as_raw())
    }
    #[cfg(not(unix))]
    {
        "owner".into()
    }
}
fn owner(b: &mut Broker, name: &str) -> Supervisor {
    b.register_supervisor(
        VerifiedPeer::from_verified_os_identity(
            local_owner(),
            format!("fixture-boot-process-{name}"),
            name.into(),
            "c".repeat(32),
        )
        .expect("local OS identity substitute"),
    )
    .expect("registered supervisor")
}
fn config(devices: &[String]) -> BrokerConfig {
    BrokerConfig {
        owner_identity: local_owner(),
        devices: devices.to_vec(),
        approved_profiles: ["group", "single"]
            .map(|id| ApprovedProfile {
                id: id.into(),
                model_sha256: "a".repeat(64),
                execution_digest: "b".repeat(64),
            })
            .to_vec(),
    }
}
fn single(d: &str, id: &str, profile: &str) -> AcquireRequest {
    AcquireRequest {
        request_id: id.into(),
        device_id: d.into(),
        mode: Holder::Local,
        profile_id: profile.into(),
        remote: None,
    }
}
struct Fixture {
    _dir: tempfile::TempDir,
    path: std::path::PathBuf,
    broker: Broker,
    supervisor: Supervisor,
    proof: Assessment,
    devices: Vec<String>,
    policy: ApprovedGpuGroup,
}
impl Fixture {
    async fn new(count: usize) -> Self {
        let dir = super::super::tests::directory();
        let path = dir.path().join("broker.sqlite");
        let devices = ids(count);
        let (digest, proof) = fit_fixture(&devices);
        let policy = ApprovedGpuGroup {
            profile_id: "group".into(),
            requirements_sha256: digest,
        };
        let mut broker =
            Broker::open_with_gpu_groups(&path, config(&devices), vec![policy.clone()])
                .expect("group configuration");
        let supervisor = owner(&mut broker, "initial");
        for device in &devices {
            broker
                .reconcile(device, &Probe::new(None))
                .await
                .expect("initial clean slot fixture")
        }
        Self {
            _dir: dir,
            path,
            broker,
            supervisor,
            proof,
            devices,
            policy,
        }
    }
    fn reserve(&mut self, key: &str) -> GroupAcquire {
        self.broker
            .reserve_local_gpu_group(&self.supervisor, key, "group", &self.proof)
            .expect("qualified group request")
    }
}
fn reserved(outcome: GroupAcquire) -> GroupReservation {
    match outcome {
        GroupAcquire::Reserved { reservation } => reservation,
        other => panic!("expected complete group, received {other:?}"),
    }
}
#[tokio::test]
async fn collect_all_members_atomically_and_never_start_or_release_a_member_alone() {
    for count in [2, 4] {
        let mut f = Fixture::new(count).await;
        let original = reserved(f.reserve("request"));
        assert_eq!(reserved(f.reserve("request")), original);
        assert_eq!(original.members.len(), count);
        assert!(matches!(
            f.broker
                .acquire(&f.supervisor, &single(&f.devices[0], "wrong-mode", "group")),
            Err(BrokerError::ProfileRejected)
        ));
        assert_eq!(
            f.broker
                .acquire(&f.supervisor, &single(&f.devices[0], "other", "single"))
                .expect("single admission"),
            AcquireResult::Busy
        );
        assert!(matches!(
            f.broker
                .confirm_start(&f.supervisor, &original.members[0], None),
            Err(BrokerError::GroupRequired)
        ));
        assert!(matches!(
            f.broker.begin_drain(&f.supervisor, &original.members[0]),
            Err(BrokerError::GroupRequired)
        ));
        let foreign = owner(&mut f.broker, "foreign");
        assert!(matches!(
            f.broker
                .begin_local_group_drain(&foreign, &original.group_id),
            Err(BrokerError::Stale)
        ));
        f.broker
            .begin_local_group_drain(&f.supervisor, &original.group_id)
            .expect("collective drain");
        f.broker
            .begin_local_group_drain(&f.supervisor, &original.group_id)
            .expect("drain replay");
        let failed = Probe::new(Some(f.devices[count - 1].clone()));
        assert!(matches!(
            f.broker
                .reconcile_gpu_group(&original.group_id, &failed)
                .await,
            Err(BrokerError::EvidenceRequired)
        ));
        for device in &f.devices {
            assert_eq!(
                f.broker.slot(device).expect("held member").state,
                "quarantined"
            );
        }
        let history: i64 = f
            .broker
            .connection
            .query_row("SELECT count(*) FROM gpu_group_probe_receipts", [], |r| {
                r.get(0)
            })
            .expect("partial observations retained");
        assert_eq!(history, count as i64 - 1);
        let recovered = Probe::new(None);
        f.broker
            .reconcile(&f.devices[0], &recovered)
            .await
            .expect("recovery routing inspects every held member");
        assert_eq!(recovered.calls.load(Ordering::SeqCst), count);
        for device in &f.devices {
            assert_eq!(
                f.broker.slot(device).expect("recovered member").state,
                "idle"
            );
        }
        assert!(matches!(
            f.broker
                .reserve_local_gpu_group(&f.supervisor, "request", "group", &f.proof),
            Err(BrokerError::Stale)
        ));
        assert!(matches!(
            f.broker
                .acquire(&f.supervisor, &single(&f.devices[0], "after", "single")),
            Ok(AcquireResult::Reserved { .. })
        ));
    }
}
#[tokio::test]
async fn blocked_last_rank_and_interrupted_transaction_do_not_reserve_earlier_ranks() {
    let mut f = Fixture::new(2).await;
    let result = f
        .broker
        .acquire(&f.supervisor, &single(&f.devices[1], "last", "single"))
        .expect("hold last physical GPU");
    let AcquireResult::Reserved { grant } = result else {
        panic!("expected single grant")
    };
    assert_eq!(f.reserve("busy"), GroupAcquire::Busy);
    assert_eq!(
        f.broker.slot(&f.devices[0]).expect("unheld first").state,
        "idle"
    );
    f.broker
        .begin_drain(&f.supervisor, &grant)
        .expect("drain one");
    f.broker
        .release(&f.supervisor, &grant, &Probe::new(None))
        .await
        .expect("original single cleanup");
    assert_eq!(f.reserve("busy"), GroupAcquire::Busy);
    f.broker.connection.execute_batch("CREATE TRIGGER interrupt_group BEFORE INSERT ON gpu_group_members WHEN NEW.rank=1 BEGIN SELECT RAISE(ABORT,'fixture injection');END;").expect("install failure fixture");
    assert!(
        f.broker
            .reserve_local_gpu_group(&f.supervisor, "retry", "group", &f.proof)
            .is_err()
    );
    for device in &f.devices {
        assert_eq!(
            f.broker.slot(device).expect("atomic rollback").state,
            "idle"
        );
    }
    assert_eq!(f.broker.connection.query_row("SELECT (SELECT count(*) FROM gpu_group_reservations)+(SELECT count(*) FROM gpu_group_members)+(SELECT count(*) FROM broker_commands WHERE request_id='retry')",[],|r|r.get::<_,i64>(0)).expect("no partial group or command"),0);
    f.broker
        .connection
        .execute_batch("DROP TRIGGER interrupt_group")
        .expect("restore fixture");
    assert_eq!(reserved(f.reserve("retry")).members.len(), 2);
}
#[tokio::test]
async fn expiry_and_restart_keep_the_whole_group_occupied_until_a_fresh_complete_round() {
    let mut f = Fixture::new(2).await;
    let original = reserved(f.reserve("hold"));
    f.broker.started = Instant::now() - Duration::from_secs(20);
    assert_eq!(f.broker.expire().expect("expire group members").len(), 2);
    let drains: i64 = f
        .broker
        .connection
        .query_row(
            "SELECT count(*) FROM broker_events WHERE kind='group.draining'",
            [],
            |r| r.get(0),
        )
        .expect("one group expiry");
    assert_eq!(drains, 1);
    drop(f.broker);
    let mut b = Broker::open(&f.path, config(&f.devices))
        .expect("restart without new group admission authority");
    let next = owner(&mut b, "after-restart");
    assert!(matches!(
        b.reserve_local_gpu_group(&next, "new", "group", &f.proof),
        Err(BrokerError::ProfileRejected)
    ));
    assert!(matches!(
        b.begin_local_group_drain(&f.supervisor, &original.group_id),
        Err(BrokerError::Unauthorized) | Err(BrokerError::Stale)
    ));
    assert!(
        b.connection
            .execute(
                "UPDATE slots SET state='idle',grant_id=NULL WHERE device_id=?",
                [&f.devices[0]]
            )
            .is_err()
    );
    assert!(
        b.connection
            .execute(
                "UPDATE gpu_group_reservations SET state='released' WHERE group_id=?",
                [&original.group_id]
            )
            .is_err()
    );
    b.reconcile(&f.devices[1], &Probe::new(None))
        .await
        .expect("every member rechecked after cold start");
    drop(b);
    let mut bad = f.policy;
    bad.requirements_sha256 = "d".repeat(64);
    assert!(matches!(
        Broker::open_with_gpu_groups(&f.path, config(&f.devices), vec![bad]),
        Err(BrokerError::Conflict)
    ));
}

#[tokio::test]
async fn stale_members_wrong_policy_conflicts_and_a_dropped_probe_cannot_liberate_any_slot() {
    let mut f = Fixture::new(2).await;
    let (_, other) = fit_fixture(&ids(4));
    assert!(matches!(
        f.broker
            .reserve_local_gpu_group(&f.supervisor, "wrong", "group", &other),
        Err(BrokerError::ProfileRejected)
    ));
    let prior = reserved(f.reserve("owned"));
    assert!(matches!(
        f.broker
            .acquire(&f.supervisor, &single(&f.devices[0], "owned", "single")),
        Err(BrokerError::Conflict)
    ));
    f.broker
        .begin_local_group_drain(&f.supervisor, &prior.group_id)
        .expect("drain");
    struct Never;
    impl ResourceProbe for Never {
        fn inspect<'a>(&'a self, _: &'a ProbeChallenge) -> ProbeFuture<'a> {
            Box::pin(std::future::pending())
        }
    }
    assert!(
        tokio::time::timeout(
            Duration::from_millis(20),
            f.broker.reconcile_gpu_group(&prior.group_id, &Never)
        )
        .await
        .is_err()
    );
    let (round, epoch, generation): (String, i64, i64) = f
        .broker
        .connection
        .query_row(
            "SELECT round_id,epoch,generation FROM gpu_group_probe_challenges WHERE device_id=?",
            [&f.devices[0]],
            |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
        )
        .expect("retained interrupted round");
    assert!(
        f.broker
            .connection
            .execute(
                "INSERT INTO gpu_group_probe_receipts VALUES(?,?,?,?,?,?,?)",
                params![
                    round,
                    prior.group_id,
                    f.devices[0],
                    epoch,
                    generation,
                    "unissued-nonce",
                    "e".repeat(64)
                ]
            )
            .is_err()
    );
    for d in &f.devices {
        assert_eq!(
            f.broker
                .slot(d)
                .expect("held after interrupted probe")
                .state,
            "quarantined"
        );
    }
    f.broker
        .reconcile_gpu_group(&prior.group_id, &Probe::new(None))
        .await
        .expect("fresh complete round");
    assert_eq!(
        f.broker
            .connection
            .query_row(
                "SELECT count(DISTINCT round_id) FROM gpu_group_probe_challenges",
                [],
                |r| r.get::<_, u32>(0)
            )
            .expect("two separate rounds"),
        2
    );
    assert!(
        f.broker
            .connection
            .execute("DELETE FROM gpu_group_probe_receipts", [])
            .is_err()
    );
}

#[test]
fn an_interrupted_v2_upgrade_keeps_prior_ledger_and_epoch_unchanged() {
    let dir = super::super::tests::directory();
    let path = dir.path().join("broker.sqlite");
    let devices = ids(2);
    let cfg = config(&devices);
    let (db, lock) = storage::open(&path).expect("old private journal");
    db.execute_batch(include_str!("../schema.sql"))
        .expect("historical v1 schema");
    db.execute_batch(include_str!("../schema-v2.sql"))
        .expect("historical v2 schema");
    db.execute(
        "INSERT INTO broker_meta(singleton,epoch,config_digest,owner) VALUES(1,7,?,?)",
        params![
            digest("broker-config-v1", &cfg).expect("original config"),
            cfg.owner_identity
        ],
    )
    .expect("original metadata");
    for id in &devices {
        db.execute(
            "INSERT INTO slots(device_id,state,epoch,generation) VALUES(?,'idle',7,4)",
            [id],
        )
        .expect("original slot");
    }
    db.execute_batch(
        "CREATE TABLE gpu_group_members(legacy INTEGER);INSERT INTO gpu_group_members VALUES(39);",
    )
    .expect("injected partial migration name");
    drop(db);
    drop(lock);
    assert!(Broker::open(&path, cfg).is_err());
    let (db, lock) = storage::open(&path).expect("inspect rollback");
    assert_eq!(
        db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))
            .expect("prior version"),
        2
    );
    assert_eq!(
        db.query_row("SELECT epoch FROM broker_meta", [], |r| r.get::<_, i64>(0))
            .expect("prior epoch"),
        7
    );
    assert_eq!(
        db.query_row("SELECT legacy FROM gpu_group_members", [], |r| r
            .get::<_, i64>(0))
            .expect("prior table"),
        39
    );
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM slots WHERE state='idle' AND generation=4",
            [],
            |r| r.get::<_, i64>(0)
        )
        .expect("prior slots"),
        2
    );
    assert_eq!(
        db.query_row(
            "SELECT count(*) FROM sqlite_schema WHERE name='gpu_group_reservations'",
            [],
            |r| r.get::<_, i64>(0)
        )
        .expect("no new partial table"),
        0
    );
    drop(db);
    drop(lock);
}

#[tokio::test]
async fn local_group_wire_carries_only_complete_reservations_and_an_exact_approved_recipe() {
    let mut f = Fixture::new(2).await;
    let mut spec: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/local-gpu-group-reservation.v1.json"
    ))
    .expect("group schema");
    spec["$ref"] = "#/$defs/ApprovedGpuGroup".into();
    assert!(
        jsonschema::validator_for(&spec)
            .expect("policy schema")
            .is_valid(&serde_json::to_value(&f.policy).expect("policy wire"))
    );
    spec["$ref"] = "#/$defs/GroupAcquire".into();
    let schema = jsonschema::validator_for(&spec).expect("reservation schema");
    for kind in [GroupAcquire::Busy, GroupAcquire::RecoveryRequired] {
        assert!(schema.is_valid(&serde_json::to_value(kind).expect("busy wire")));
    }
    let mut recorded = serde_json::to_value(f.reserve("wire")).expect("group wire");
    assert!(schema.is_valid(&recorded));
    recorded["reservation"]["members"][0]["mode"] = "remote".into();
    assert!(!schema.is_valid(&recorded));
    recorded["reservation"]["members"][0]["mode"] = "local".into();
    recorded["reservation"]["members"][0]["slot_generation"] = serde_json::json!(23);
    let trigger: String = f
        .broker
        .connection
        .query_row(
            "SELECT sql FROM sqlite_schema WHERE name='broker_commands_no_update'",
            [],
            |r| r.get(0),
        )
        .expect("original immutability constraint");
    f.broker
        .connection
        .execute_batch("DROP TRIGGER broker_commands_no_update")
        .expect("isolated tamper fixture");
    f.broker
        .connection
        .execute(
            "UPDATE broker_commands SET result=? WHERE request_id='wire'",
            [recorded.to_string()],
        )
        .expect("alter recorded generation");
    f.broker
        .connection
        .execute_batch(&trigger)
        .expect("restore constraint");
    assert!(matches!(
        f.broker
            .reserve_local_gpu_group(&f.supervisor, "wire", "group", &f.proof),
        Err(BrokerError::RecoveryRequired)
    ));
}

#[tokio::test]
async fn stale_resource_observation_creates_neither_command_nor_member() {
    let mut f = Fixture::new(2).await;
    f.proof.age_fixture();
    assert!(matches!(
        f.broker
            .reserve_local_gpu_group(&f.supervisor, "stale", "group", &f.proof),
        Err(BrokerError::ProfileRejected)
    ));
    assert_eq!(f.broker.connection.query_row("SELECT (SELECT count(*) FROM gpu_group_members)+(SELECT count(*) FROM broker_commands WHERE request_id='stale')",[],|r|r.get::<_,i64>(0)).expect("no stale admission"),0);
}

#[cfg(unix)]
#[tokio::test]
async fn closed_receipt_reads_preserve_epoch_original_grants_and_private_workspace_boundaries() {
    let mut f = Fixture::new(2).await;
    assert!(matches!(
        ClosedGroupReader::open(&f.path),
        Err(BrokerError::Busy)
    ));
    let group = reserved(f.reserve("private-group"));
    let group_id = group.group_id.clone();
    let other = owner(&mut f.broker, "other");
    assert!(
        f.broker
            .gpu_group_receipt(&other, "private-group")
            .expect("private owner lookup")
            .is_none()
    );
    let initial = f
        .broker
        .gpu_group_receipt(&f.supervisor, "private-group")
        .expect("own receipt")
        .expect("existing");
    assert_eq!(
        initial.group.expect("reserved group").cleanup_progress,
        "none"
    );
    f.broker
        .begin_local_group_drain(&f.supervisor, &group_id)
        .expect("drain");
    assert!(
        f.broker
            .reconcile_gpu_group(&group_id, &Probe::new(Some(f.devices[1].clone())))
            .await
            .is_err()
    );
    let view = f
        .broker
        .gpu_group_receipt(&f.supervisor, "private-group")
        .expect("partial receipt")
        .expect("group")
        .group
        .expect("history");
    assert_eq!(view.cleanup_progress, "partial");
    assert_eq!(
        view.members
            .iter()
            .filter(|m| m.confirmed_in_last_round)
            .count(),
        1
    );
    f.broker
        .invalidate(Invalidation::DeviceReset)
        .expect("new epoch fences old challenges");
    let epoch = f.broker.epoch;
    let events: i64 = f
        .broker
        .connection
        .query_row("SELECT count(*) FROM broker_events", [], |r| r.get(0))
        .expect("watermark");
    drop(f.broker);
    let first = ClosedGroupReader::open(&f.path).expect("read-only broker");
    let second = ClosedGroupReader::open(&f.path).expect("shared readers");
    assert!(matches!(
        Broker::open(&f.path, config(&f.devices)),
        Err(BrokerError::Busy)
    ));
    let receipt = first
        .gpu_group_receipt("private-group")
        .expect("closed receipt")
        .expect("original request");
    assert_eq!(receipt.journal_epoch, epoch.to_string());
    let saved = receipt.group.expect("group remains under recovery");
    assert_eq!(saved.cleanup_progress, "superseded_by_epoch");
    assert_eq!(saved.cleanup_rounds, "1");
    assert_eq!(
        saved.members[0].original_grant_id,
        group.members[0].grant_id
    );
    assert!(
        second
            .gpu_group_receipt("missing")
            .expect("missing receipt")
            .is_none()
    );
    drop(first);
    drop(second);
    let (db, lock) = storage::open(&f.path).expect("check unchanged durable state");
    assert_eq!(
        db.query_row(
            "SELECT epoch,(SELECT count(*) FROM broker_events) FROM broker_meta",
            [],
            |r| Ok((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?))
        )
        .expect("untouched epoch and audit"),
        (epoch, events)
    );
    drop(db);
    drop(lock);
    let mut b = Broker::open(&f.path, config(&f.devices)).expect("real owner restarts");
    b.reconcile_gpu_group(&group_id, &Probe::new(None))
        .await
        .expect("complete new round");
    let sup = owner(&mut b, "new-owner");
    let g = b
        .acquire(&sup, &single(&f.devices[0], "separate-single", "single"))
        .expect("new single allocation");
    let AcquireResult::Reserved { grant: new_grant } = g else {
        panic!("new single not admitted")
    };
    drop(b);
    let receipt = ClosedGroupReader::open(&f.path)
        .expect("reopen original receipt")
        .gpu_group_receipt("private-group")
        .expect("read")
        .expect("present");
    let bytes = serde_json::to_string(&receipt).expect("group wire");
    assert!(!bytes.contains(&new_grant.grant_id));
    let spec: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../../server/contracts/json-schema/local-gpu-group-receipt.v1.json"
    ))
    .expect("cold broker receipt schema");
    let validator = jsonschema::validator_for(&spec).expect("receipt validator");
    let mut value: serde_json::Value = serde_json::from_str(&bytes).expect("wire JSON");
    assert!(validator.is_valid(&value));
    assert!(validator.is_valid(&serde_json::Value::Null));
    value["group"]["launch_permit"] = true.into();
    assert!(!validator.is_valid(&value));
    let closed = receipt.group.expect("original group");
    assert_eq!(closed.recorded_state, "released");
    assert_eq!(closed.cleanup_rounds, "2");
    assert_eq!(closed.cleanup_progress, "complete");
    assert!(closed.members.iter().all(|m| m.confirmed_in_last_round));
}
#[cfg(unix)]
#[test]
fn the_offline_reader_never_creates_a_missing_broker_or_upgrades_another_owners_journal() {
    use std::os::unix::fs::PermissionsExt;
    let dir = super::super::tests::directory();
    let path = dir.path().join("ledger.sqlite");
    assert!(ClosedGroupReader::open(&path).is_err());
    assert_eq!(
        std::fs::read_dir(dir.path())
            .expect("private fixture")
            .count(),
        0
    );
    let mut cfg = config(&ids(2));
    cfg.owner_identity = "other-owner".into();
    drop(Broker::open(&path, cfg).expect("different logical owner"));
    assert!(matches!(
        ClosedGroupReader::open(&path),
        Err(BrokerError::Unauthorized)
    ));
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644))
        .expect("weak test mode");
    assert!(matches!(
        ClosedGroupReader::open(&path),
        Err(BrokerError::StoragePolicy)
    ));
}
