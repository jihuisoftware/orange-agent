//! One supplier, five separately authenticated submitters with funds and immutable input bindings.
use super::*;

pub(super) async fn buyer(d: &Device, team: bool) -> InputFixture {
    let f = setup_input_for_device(
        d.clone(),
        &"b".repeat(64),
        &"c".repeat(64),
        String::from("private"),
        32,
        InputAdmission {
            organization: team,
            meter: None,
            deadline_seconds: 3600,
        },
    )
    .await;
    bind(&f).await;
    f
}

pub(super) async fn input_connection(
    f: &InputFixture,
) -> (
    Running,
    mpsc::Sender<worker::WorkerFrame>,
    Streaming<worker::ServerFrame>,
) {
    let gateway = input_gateway(f).await;
    let (sender, stream) = input_at(f, gateway.port).await;
    (gateway, sender, stream)
}

pub(super) async fn input_gateway(f: &InputFixture) -> Running {
    if let Some(exe) = std::env::var_os("ORANGE_BUYER_DISPATCH_GATEWAY") {
        let url = std::env::var("ORANGE_TEST_DATABASE_URL").expect("owned database");
        let standalone = historical_gateway::HistoricalGateway::start_buyer_dispatch(
            &PathBuf::from(exe),
            &url,
            &f.root,
        )
        .await;
        let port = standalone.port;
        let (stop, stopped) = oneshot::channel();
        let handle = tokio::spawn(async move {
            let _ = stopped.await;
            standalone.stop().await;
            println!("installed_buyer_gate_verified");
            Ok(())
        });
        Running { port, stop, handle }
    } else {
        Running::start_with_input(&f.d.store, Some(f.objects.reader())).await
    }
}

pub(super) async fn input_at(
    f: &InputFixture,
    port: u16,
) -> (
    mpsc::Sender<worker::WorkerFrame>,
    Streaming<worker::ServerFrame>,
) {
    let mut connection = gateway_client(port, Some(&f.d.certificate))
        .await
        .expect("mTLS client");
    let mut frame = hello(&f.d.node);
    let Some(worker_frame::Body::Hello(h)) = frame.body.as_mut() else {
        panic!("hello")
    };
    h.node_control_version = 2;
    h.execution_control_version = 2;
    h.input_artifacts_version = 1;
    h.rejection_receipts_version = 1;
    let (sender, mut stream) = control(&mut connection, frame).await.expect("connect");
    assert_eq!(welcome(&mut stream).await.input_artifacts_version, 1);
    (sender, stream)
}

#[tokio::test]
async fn revoked_older_buyers_do_not_block_another_tenant_and_only_restored_authority_is_admitted()
{
    let d = device("client-dispatch-shared").await;
    let suspended = buyer(&d, false).await;
    let withdrawn = buyer(&d, true).await;
    let left = buyer(&d, true).await;
    let viewer = buyer(&d, true).await;
    let ready = buyer(&d, true).await;
    let pool = d.store.pool();
    sqlx::query("UPDATE users SET active=false WHERE user_id=$1")
        .bind(&suspended.user)
        .execute(pool)
        .await
        .expect("disable first buyer");
    sqlx::query("UPDATE budget_user_grants SET can_submit=false WHERE user_id=$1")
        .bind(&withdrawn.user)
        .execute(pool)
        .await
        .expect("withdraw second buyer's budget");
    sqlx::query("UPDATE memberships SET active=false WHERE user_id=$1 AND organization_id=$2")
        .bind(&left.user)
        .bind(&left.owner)
        .execute(pool)
        .await
        .expect("remove third buyer");
    sqlx::query("UPDATE memberships SET role='viewer' WHERE user_id=$1 AND organization_id=$2")
        .bind(&viewer.user)
        .bind(&viewer.owner)
        .execute(pool)
        .await
        .expect("fourth buyer only reads");
    let old_jobs = [&suspended.job, &withdrawn.job, &left.job, &viewer.job];
    let (gateway, sender, mut stream) = input_connection(&ready).await;
    let first = prestart_retry::offer(&mut stream).await;
    assert_eq!(first.lease.as_ref().expect("lease").job_id, ready.job);
    for job in old_jobs {
        let (attempts,hold):(i64,i64)=sqlx::query_as("SELECT (SELECT count(*) FROM worker_execution_attempts WHERE job_id=j.job_id),w.reserved_gift
            FROM jobs j JOIN wallets w USING(owner_id) WHERE j.job_id=$1 AND settlement_state='pending'").bind(job).fetch_one(pool).await.expect("unchanged older job");
        assert_eq!((attempts, hold), (0, 100));
    }
    sqlx::query("UPDATE budget_user_grants SET can_submit=true WHERE user_id=$1")
        .bind(&withdrawn.user)
        .execute(pool)
        .await
        .expect("restore original budget grant");
    prestart_retry::reject(
        &sender,
        &mut stream,
        &first,
        worker::AckResult::ProtocolRejected,
    )
    .await;
    let second = prestart_retry::offer(&mut stream).await;
    assert_eq!(
        second.lease.as_ref().expect("restored buyer lease").job_id,
        withdrawn.job
    );
    // Revoke between selection and ACK. The live start barrier must still check the buyer.
    sqlx::query("UPDATE budget_user_grants SET can_submit=false WHERE user_id=$1")
        .bind(&withdrawn.user)
        .execute(pool)
        .await
        .expect("revoke while offered");
    execution_cases::send(&sender, &execution_cases::ack(&second)).await;
    execution_cases::refused(&mut stream).await;
    let starts:i64=sqlx::query_scalar("SELECT count(*) FROM worker_execution_events e JOIN worker_execution_attempts a USING(attempt_id) WHERE a.job_id=$1 AND e.kind='start.granted'")
        .bind(&withdrawn.job).fetch_one(pool).await.expect("count durable starts");
    assert_eq!(starts, 0);
    drop((sender, stream));
    gateway.stop().await;
    for f in [suspended, withdrawn, left, viewer, ready] {
        f.objects.drain().await.expect("drain fixture storage");
    }
    println!(
        "buyer_dispatch: withheld_before_offer=4 admitted_unrelated=1 restored_original=1 starts_after_revocation=0"
    );
}
