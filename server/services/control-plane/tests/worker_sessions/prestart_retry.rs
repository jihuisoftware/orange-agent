//! Real database, TLS control messages and original credit holds with explicit test ACKs.
use super::execution_cases::{ack, queued, refused, send};
use super::*;
use orange_control_plane::store::QueueExpiryCursor;
use sqlx::Row;

type Stream = Streaming<worker::ServerFrame>;
type Sender = mpsc::Sender<worker::WorkerFrame>;

async fn next_frame(stream: &mut Stream) -> server_frame::Body {
    tokio::time::timeout(Duration::from_secs(15), stream.message())
        .await
        .expect("server frame deadline")
        .expect("valid control")
        .expect("connected")
        .body
        .expect("typed frame")
}

pub(super) async fn offer(stream: &mut Stream) -> worker::Assignment {
    let server_frame::Body::Assignment(a) = next_frame(stream).await else {
        panic!("expected assignment")
    };
    a
}

pub(super) async fn current_gateway(d: &Device) -> Running {
    #[cfg(unix)]
    if let Some(bin) = std::env::var_os("ORANGE_PRESTART_INSTALLED_BIN") {
        let gateway = historical_gateway::HistoricalGateway::start_prestart(
            &PathBuf::from(bin).join("orange-worker-gateway"),
            &std::env::var("ORANGE_TEST_DATABASE_URL").expect("owned database URL"),
        )
        .await;
        let port = gateway.port;
        let (stop, stopped) = oneshot::channel();
        let handle = tokio::spawn(async move {
            let _ = stopped.await;
            gateway.stop().await;
            println!("installed_prestart_gateway_stopped");
            Ok(())
        });
        return Running { port, stop, handle };
    }
    Running::start(&d.store).await
}

async fn recover_terminal(d: &Device, job: &str) {
    #[cfg(unix)]
    if let Some(bin) = std::env::var_os("ORANGE_PRESTART_INSTALLED_BIN") {
        use std::os::unix::fs::PermissionsExt;
        let storage = tempfile::tempdir().expect("private artifact root");
        std::fs::set_permissions(storage.path(), std::fs::Permissions::from_mode(0o700))
            .expect("restrict artifact root");
        let mut child = tokio::process::Command::new(PathBuf::from(bin).join("orange-user-api"))
            .env_clear()
            .env("ORANGE_ENV", "development")
            .env("ORANGE_USER_BIND", "127.0.0.1:0")
            .env(
                "DATABASE_URL",
                std::env::var("ORANGE_TEST_DATABASE_URL").expect("owned database URL"),
            )
            .env(
                "ORANGE_USER_CONFIG_FILE",
                std::env::var_os("ORANGE_TEST_USER_CONFIG_FILE")
                    .expect("development identity config"),
            )
            .env("ORANGE_ARTIFACT_ROOT", storage.path())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("installed user API");
        tokio::time::timeout(Duration::from_secs(75), async {
            loop {
                if let Some(status)=child.try_wait().expect("inspect maintenance process"){
                    use tokio::io::AsyncReadExt;
                    let mut body=Vec::new();
                    child.stderr.take().expect("captured startup diagnostics").take(8192).read_to_end(&mut body).await.expect("read bounded startup diagnostics");
                    let codes:Vec<String>=body.split(|c|*c==b'\n').filter_map(|line|{
                        let record:serde_json::Value=serde_json::from_slice(line).ok()?;
                        record["code"].as_str().filter(|v|v.bytes().all(|b|b.is_ascii_uppercase()||b==b'_')).map(str::to_owned)
                    }).collect();
                    panic!("owned API exited before settlement with {status} and diagnostic codes {codes:?}");
                }
                if d.store.job(&d.owner, job).await.expect("read settlement status").settlement_state == "settled" {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(80)).await;
            }
        })
        .await
        .expect("installed maintenance release");
        let pid =
            rustix::process::Pid::from_raw(child.id().expect("live maintenance child") as i32)
                .expect("valid child process ID");
        rustix::process::kill_process(pid, rustix::process::Signal::INT)
            .expect("stop owned maintenance process");
        assert!(
            tokio::time::timeout(Duration::from_secs(12), child.wait())
                .await
                .expect("maintenance shutdown deadline")
                .expect("wait for maintenance process")
                .success()
        );
        println!("installed_prestart_maintenance_recovered");
        return;
    }
    assert_eq!(
        d.store
            .maintain_queued_ready(&mut QueueExpiryCursor::default(), 100)
            .await
            .expect("recover confirmed release"),
        (1, 0)
    );
}

async fn open(cert: &str) -> (Device, Running, String, Sender, Stream, worker::Assignment) {
    let d = device(cert).await;
    let job = queued(&d).await;
    let server = current_gateway(&d).await;
    let (sender, mut stream) = negotiated(&d, &server).await;
    let a = offer(&mut stream).await;
    (d, server, job, sender, stream, a)
}
pub(super) async fn negotiated(d: &Device, server: &Running) -> (Sender, Stream) {
    negotiated_at(d, server.port).await
}
pub(super) async fn negotiated_at(d: &Device, port: u16) -> (Sender, Stream) {
    let mut packet = hello(&d.node);
    let Some(worker_frame::Body::Hello(h)) = &mut packet.body else {
        unreachable!()
    };
    h.node_control_version = 2;
    h.execution_control_version = 2;
    h.rejection_receipts_version = 1;
    let mut client = gateway_client(port, Some(&d.certificate))
        .await
        .expect("mTLS");
    let (sender, mut stream) = control(&mut client, packet).await.expect("connection");
    assert_eq!(welcome(&mut stream).await.rejection_receipts_version, 1);
    (sender, stream)
}
pub(super) async fn reject(
    sender: &Sender,
    stream: &mut Stream,
    a: &worker::Assignment,
    reason: worker::AckResult,
) -> worker::Acknowledge {
    let negative = worker::Acknowledge {
        transient_capacity: reason == worker::AckResult::ResourceRejected,
        command_id: a.command_id.clone(),
        payload_digest: a.payload_digest.clone(),
        lease: a.lease.clone(),
        result: reason as i32,
        ..Default::default()
    };
    send(sender, &negative).await;
    let server_frame::Body::RejectionReceipt(receipt) = next_frame(stream).await else {
        panic!("missing negative receipt")
    };
    assert_eq!(receipt.result, negative.result);
    assert_eq!(receipt.lease, a.lease);
    assert!(!receipt.receipt_id.is_empty());
    negative
}

async fn verify_release(d: &Device, job: &str, attempts: i64, final_event: &str) {
    let row=sqlx::query("SELECT w.gift,w.reserved_gift,b.reserved,j.execution_state,j.settlement_state,j.charge,
        (SELECT count(*) FROM worker_execution_attempts WHERE job_id=j.job_id) AS attempts,
        (SELECT count(*) FROM ledger_transactions WHERE owner_id=j.owner_id AND business_key='release:'||j.job_id) AS releases,
        (SELECT count(*) FROM outbox WHERE entity_id=j.job_id AND event_type=$2) AS terminal_events,
        (SELECT count(*) FROM outbox WHERE entity_id=j.job_id AND event_type='job.attempt_reset') AS resets,
        (SELECT count(*) FROM worker_prestart_settlements x JOIN ledger_transactions t USING(transaction_id)
         WHERE x.job_id=j.job_id AND t.business_key='release:'||j.job_id) AS receipts
        FROM jobs j JOIN wallets w USING(owner_id) JOIN budget_roots b USING(root_budget_id) WHERE j.job_id=$1")
        .bind(job).bind(final_event).fetch_one(d.store.pool()).await.expect("financial facts");
    assert_eq!(row.get::<String, _>("execution_state"), "failed");
    assert_eq!(row.get::<String, _>("settlement_state"), "settled");
    for (field, expected) in [
        ("charge", 0),
        ("gift", 1000),
        ("reserved_gift", 0),
        ("reserved", 0),
        ("attempts", attempts),
        ("releases", 1),
        ("terminal_events", 1),
        ("resets", attempts - 1),
        ("receipts", 1),
    ] {
        assert_eq!(row.get::<i64, _>(field), expected, "{field}");
    }
}

#[tokio::test]
async fn three_confirmed_capacity_rejections_rotate_leases_and_release_the_original_hold_once() {
    let (d, server, job, sender, mut stream, mut current) = open("client-aa").await;
    let mut previous = None;
    for number in 1..=3 {
        let lease = current.lease.clone().expect("offered lease");
        assert_eq!(lease.job_id, job);
        let row:(i16,Option<String>)=sqlx::query_as("SELECT attempt_number,replaces_attempt_id FROM worker_execution_attempts WHERE attempt_id=$1")
            .bind(&lease.attempt_id).fetch_one(d.store.pool()).await.expect("read durable attempt ancestry");
        assert_eq!(row, (number, previous.clone()));
        let negative = reject(
            &sender,
            &mut stream,
            &current,
            worker::AckResult::ResourceRejected,
        )
        .await;
        // Lost receipt replay must not reschedule the delay or add a rejection event.
        send(&sender, &negative).await;
        assert!(matches!(
            next_frame(&mut stream).await,
            server_frame::Body::RejectionReceipt(_)
        ));
        assert_eq!(
            d.store
                .job(&d.owner, &job)
                .await
                .expect("read original held job")
                .settlement_state,
            "pending"
        );
        previous = Some(lease.attempt_id.clone());
        if number < 3 {
            current = offer(&mut stream).await;
            let next = current.lease.as_ref().expect("replacement lease");
            assert_ne!(lease.attempt_id, next.attempt_id);
            assert_ne!(lease.lease_id, next.lease_id);
            assert!(next.fencing_token > lease.fencing_token);
        }
    }
    assert_eq!(
        d.store
            .maintain_queued_ready(&mut QueueExpiryCursor::default(), 100)
            .await
            .expect("settle exhausted queue"),
        (1, 0)
    );
    d.store
        .maintain_queued_ready(&mut QueueExpiryCursor::default(), 100)
        .await
        .expect("repeat maintenance scan");
    verify_release(&d, &job, 3, "job.capacity_exhausted").await;
    drop(sender);
    drop(stream);
    server.stop().await;
}

#[tokio::test]
async fn protocol_rejection_does_not_consume_three_offers_and_settlement_recovers_after_rollback() {
    let (d, server, job, sender, mut stream, first) = open("client-ab").await;
    reject(
        &sender,
        &mut stream,
        &first,
        worker::AckResult::ProtocolRejected,
    )
    .await;
    let suffix = Uuid::new_v4().simple().to_string();
    let fault=format!("CREATE FUNCTION reject_release_{suffix}() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
        RAISE EXCEPTION 'test terminal settlement rollback'; END $$; CREATE TRIGGER fail_{suffix} BEFORE INSERT ON worker_prestart_settlements
        FOR EACH ROW WHEN (NEW.job_id='{job}') EXECUTE FUNCTION reject_release_{suffix}()");
    sqlx::raw_sql(sqlx::AssertSqlSafe(fault))
        .execute(d.store.pool())
        .await
        .expect("install rollback trigger");
    assert_eq!(
        d.store
            .maintain_queued_ready(&mut QueueExpiryCursor::default(), 100)
            .await
            .expect("observe rolled-back settlement"),
        (0, 1)
    );
    assert_eq!(
        d.store
            .job(&d.owner, &job)
            .await
            .expect("read job after rollback")
            .settlement_state,
        "pending"
    );
    let held: (i64, i64) =
        sqlx::query_as("SELECT gift,reserved_gift FROM wallets WHERE owner_id=$1")
            .bind(&d.owner)
            .fetch_one(d.store.pool())
            .await
            .expect("read intact wallet buckets");
    assert_eq!(held, (900, 100));
    sqlx::raw_sql(sqlx::AssertSqlSafe(format!("DROP TRIGGER fail_{suffix} ON worker_prestart_settlements; DROP FUNCTION reject_release_{suffix}()")))
        .execute(d.store.pool()).await.expect("remove injected fault");
    recover_terminal(&d, &job).await;
    verify_release(&d, &job, 1, "job.configuration_rejected").await;
    drop(sender);
    drop(stream);
    server.stop().await;
}

#[tokio::test]
async fn obsolete_ack_cannot_start_the_replacement_or_release_an_uncertain_slot() {
    let (d, server, job, sender, mut stream, first) = open("client-ac").await;
    reject(
        &sender,
        &mut stream,
        &first,
        worker::AckResult::ResourceRejected,
    )
    .await;
    let second = offer(&mut stream).await;
    send(&sender, &ack(&first)).await;
    refused(&mut stream).await;
    drop(sender);
    drop(stream);
    let id = second.lease.expect("replacement lease identity").attempt_id;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let state: String = sqlx::query_scalar(
                "SELECT state FROM worker_execution_attempts WHERE attempt_id=$1",
            )
            .bind(&id)
            .fetch_one(d.store.pool())
            .await
            .expect("read fenced state");
            if state == "unknown" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(30)).await;
        }
    })
    .await
    .expect("disconnected attempt fenced");
    d.store
        .maintain_queued_ready(&mut QueueExpiryCursor::default(), 100)
        .await
        .expect("scan uncertain queue");
    let facts: (i64, i64, i64) = sqlx::query_as(
        "SELECT
        (SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),
        (SELECT count(*) FROM worker_ready_prestart_retries WHERE job_id=$1),
        (SELECT reserved_gift FROM wallets WHERE owner_id=$2)",
    )
    .bind(&job)
    .bind(&d.owner)
    .fetch_one(d.store.pool())
    .await
    .expect("read attempt count and retained hold");
    assert_eq!(facts, (2, 0, 100));
    assert_eq!(
        d.store
            .job(&d.owner, &job)
            .await
            .expect("read uncharged job")
            .charge,
        None
    );
    server.stop().await;
}

#[tokio::test]
async fn a_reconnected_worker_can_start_the_replacement_once_and_cannot_settle_the_old_attempt() {
    let (d, server, job, sender, mut stream, first) = open("client-ad").await;
    reject(
        &sender,
        &mut stream,
        &first,
        worker::AckResult::ResourceRejected,
    )
    .await;
    drop(sender);
    drop(stream);
    let (sender, mut stream) = negotiated(&d, &server).await;
    let second = offer(&mut stream).await;
    assert_ne!(second.session_id, first.session_id);
    assert!(
        second
            .lease
            .as_ref()
            .expect("replacement lease epoch")
            .connection_epoch
            > first
                .lease
                .as_ref()
                .expect("original lease epoch")
                .connection_epoch
    );
    let accepted = ack(&second);
    send(&sender, &accepted).await;
    let server_frame::Body::Start(grant) = next_frame(&mut stream).await else {
        panic!("expected valid start")
    };
    assert_eq!(grant.lease, second.lease);
    send(&sender, &accepted).await;
    let server_frame::Body::Start(replay) = next_frame(&mut stream).await else {
        panic!("expected original start")
    };
    assert_eq!(replay, grant);
    let view = d.store.job(&d.owner, &job).await.expect("read running job");
    assert_eq!(view.execution_state, "running");
    assert_eq!(view.settlement_state, "pending");
    assert_eq!(view.charge, None);
    let facts:(i64,i64,i64)=sqlx::query_as("SELECT
        (SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),
        (SELECT count(*) FROM worker_execution_events e JOIN worker_execution_attempts a USING(attempt_id) WHERE a.job_id=$1 AND e.kind='start.granted'),
        (SELECT count(*) FROM worker_prestart_settlements WHERE job_id=$1)").bind(&job).fetch_one(d.store.pool()).await.expect("read unique grant and unsettled attempt");
    assert_eq!(facts, (2, 1, 0));
    drop(sender);
    drop(stream);
    server.stop().await;
}

#[tokio::test]
async fn upgrading_a_live_schema90_session_never_reclassifies_a_historical_negative_receipt() {
    let url = std::env::var("ORANGE_TEST_PRESTART_OLD_DATABASE").expect("owned upgrade database");
    assert!(
        url.rsplit('/')
            .next()
            .is_some_and(|name| name.starts_with("orange_prestart_old_"))
    );
    let pool = sqlx::postgres::PgPoolOptions::new()
        .max_connections(2)
        .connect(&url)
        .await
        .expect("connect to historical database");
    let store = Store::from_pool(pool);
    sqlx::migrate::Migrator::with_migrations(
        sqlx::migrate!()
            .iter()
            .filter(|m| m.version <= 90)
            .cloned()
            .collect(),
    )
    .run(store.pool())
    .await
    .expect("actual schema 90");
    let d = device_in(store, "client-ae").await;
    let job = queued(&d).await;
    let server = Running::start(&d.store).await;
    let (sender, mut stream) = negotiated(&d, &server).await;
    let first = offer(&mut stream).await;
    let negative = worker::Acknowledge {
        command_id: first.command_id.clone(),
        payload_digest: first.payload_digest.clone(),
        lease: first.lease.clone(),
        result: worker::AckResult::ResourceRejected as i32,
        ..Default::default()
    };
    send(&sender, &negative).await;
    assert!(matches!(
        next_frame(&mut stream).await,
        server_frame::Body::RejectionReceipt(_)
    ));
    let original: (String, String) = sqlx::query_as(
        "SELECT rejection_receipt_id,ack_digest FROM worker_execution_attempts WHERE job_id=$1",
    )
    .bind(&job)
    .fetch_one(d.store.pool())
    .await
    .expect("original receipt and digest");
    d.store
        .migrate()
        .await
        .expect("upgrade with the original stream connected");
    send(&sender, &negative).await;
    let server_frame::Body::RejectionReceipt(replayed) = next_frame(&mut stream).await else {
        panic!("historical receipt")
    };
    assert_eq!(replayed.receipt_id, original.0);
    let facts:(i16,Option<String>,Option<String>,String,String)=sqlx::query_as(
        "SELECT attempt_number,replaces_attempt_id,prestart_outcome,rejection_receipt_id,ack_digest FROM worker_execution_attempts WHERE job_id=$1")
        .bind(&job).fetch_one(d.store.pool()).await.expect("read migrated attempt provenance");
    assert_eq!(facts, (1, None, None, original.0, original.1));
    assert_eq!(
        d.store
            .maintain_queued_ready(&mut QueueExpiryCursor::default(), 100)
            .await
            .expect("scan historical receipt"),
        (0, 0)
    );
    assert_eq!(
        d.store
            .job(&d.owner, &job)
            .await
            .expect("read preserved settlement state")
            .settlement_state,
        "pending"
    );
    let mut changed = negative;
    changed.transient_capacity = true;
    send(&sender, &changed).await;
    refused(&mut stream).await;
    let count:i64=sqlx::query_scalar("SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1 AND prestart_outcome IS NOT NULL")
        .bind(&job).fetch_one(d.store.pool()).await.expect("count classified historic attempts");
    assert_eq!(count, 0);
    drop(sender);
    drop(stream);
    server.stop().await;
}

#[tokio::test]
async fn a_cancelled_queue_cannot_use_a_due_capacity_retry_or_obtain_a_second_refund() {
    let (d, server, job, sender, mut stream, first) = open("client-af").await;
    reject(
        &sender,
        &mut stream,
        &first,
        worker::AckResult::ResourceRejected,
    )
    .await;
    d.store
        .cancel_queued(&d.owner, &job, "cancel-during-backoff")
        .await
        .expect("cancel queued job");
    tokio::time::sleep(Duration::from_millis(2200)).await;
    assert_eq!(
        d.store
            .maintain_queued_ready(&mut QueueExpiryCursor::default(), 100)
            .await
            .expect("scan cancelled job"),
        (0, 0)
    );
    let row:(i64,i64,i64,i64)=sqlx::query_as("SELECT (SELECT count(*) FROM worker_ready_prestart_retries WHERE job_id=$1),
        (SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1),(SELECT count(*) FROM worker_prestart_settlements WHERE job_id=$1),
        (SELECT count(*) FROM ledger_transactions WHERE owner_id=$2 AND business_key='release:'||$1)")
        .bind(&job).bind(&d.owner).fetch_one(d.store.pool()).await.expect("read cancellation and release counts");
    assert_eq!(row, (0, 1, 0, 1));
    let view = d
        .store
        .job(&d.owner, &job)
        .await
        .expect("read cancelled job");
    assert_eq!(view.execution_state, "cancelled");
    assert_eq!(
        view.charge.expect("settled cancellation charge").0.units(),
        0
    );
    drop(sender);
    drop(stream);
    server.stop().await;
}
