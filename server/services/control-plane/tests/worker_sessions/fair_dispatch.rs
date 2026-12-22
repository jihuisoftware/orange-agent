//! Multiple real gateway instances use the same owner limit. No inference or paid service.
use super::{
    execution_cases::queued_for,
    prestart_retry::{current_gateway, negotiated, offer, reject},
    *,
};
use sqlx::Row;

async fn consumer(d: &Device) -> String {
    let id = Uuid::new_v4().to_string();
    sqlx::query(
        "WITH added AS (INSERT INTO owners(owner_id) VALUES($1) RETURNING owner_id)
        INSERT INTO wallets(owner_id,gift) SELECT owner_id,2000 FROM added",
    )
    .bind(&id)
    .execute(d.store.pool())
    .await
    .expect("fund independent consumer");
    id
}
async fn limit(d: &Device, owner: &str, value: i32) {
    assert_eq!(
        sqlx::query("UPDATE worker_dispatch_owners SET concurrency_limit=$2 WHERE owner_id=$1")
            .bind(owner)
            .bind(value)
            .execute(d.store.pool())
            .await
            .expect("set test owner limit")
            .rows_affected(),
        1
    );
}
async fn occupancy(d: &Device, owner: &str) -> i64 {
    let (accounted, actual):(i64,i64)=sqlx::query_as("SELECT p.occupied,(SELECT count(*) FROM jobs j
        JOIN worker_execution_attempts a USING(job_id) WHERE j.owner_id=p.owner_id AND a.state IN ('offered','started','unknown'))
        FROM worker_dispatch_owners p WHERE p.owner_id=$1").bind(owner).fetch_one(d.store.pool()).await.expect("read accounted and actual occupancy");
    assert_eq!(accounted, actual);
    accounted
}
fn job(a: &worker::Assignment) -> &str {
    &a.lease.as_ref().expect("lease").job_id
}
#[tokio::test]
async fn backlogged_consumers_rotate_in_fifo_order_and_due_retry_keeps_its_original_place() {
    let d = device("client-dispatch-shared").await;
    let a = consumer(&d).await;
    let b = consumer(&d).await;
    let a1 = queued_for(&d, &a, 3600).await;
    let a2 = queued_for(&d, &a, 3600).await;
    let b1 = queued_for(&d, &b, 3600).await;
    let b2 = queued_for(&d, &b, 3600).await;
    let gateway = current_gateway(&d).await;
    let (sender, mut stream) = negotiated(&d, &gateway).await;
    let first = offer(&mut stream).await;
    assert_eq!(job(&first), a1);
    reject(
        &sender,
        &mut stream,
        &first,
        worker::AckResult::ResourceRejected,
    )
    .await;
    let second = offer(&mut stream).await;
    assert_eq!(job(&second), b1);
    // Avoid duplicate offer frames while holding the second assignment. The retry delay
    // is database time and is enforced by the original negotiated rejection receipt.
    limit(&d, &a, 0).await;
    limit(&d, &b, 0).await;
    reject(
        &sender,
        &mut stream,
        &second,
        worker::AckResult::ProtocolRejected,
    )
    .await;
    tokio::time::timeout(Duration::from_secs(6), async {
        loop {
            let ready: bool = sqlx::query_scalar(
                "SELECT EXISTS(SELECT 1 FROM worker_ready_prestart_retries WHERE job_id=$1)",
            )
            .bind(&a1)
            .fetch_one(d.store.pool())
            .await
            .expect("check retry deadline");
            if ready {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("durable retry eligible");
    sqlx::query("UPDATE worker_dispatch_owners SET concurrency_limit=2 WHERE owner_id IN ($1,$2)")
        .bind(&a)
        .bind(&b)
        .execute(d.store.pool())
        .await
        .expect("restore both dispatch limits");
    for expected in [&a1, &b2, &a2] {
        let current = offer(&mut stream).await;
        assert_eq!(job(&current), expected);
        reject(
            &sender,
            &mut stream,
            &current,
            worker::AckResult::ProtocolRejected,
        )
        .await;
    }
    assert_eq!(occupancy(&d, &a).await, 0);
    assert_eq!(occupancy(&d, &b).await, 0);
    let row=sqlx::query("SELECT count(*) AS attempts,count(DISTINCT job_id) AS jobs FROM worker_execution_attempts a JOIN jobs USING(job_id) WHERE owner_id IN ($1,$2)")
        .bind(&a).bind(&b).fetch_one(d.store.pool()).await.expect("count jobs and attempts");
    assert_eq!(
        (row.get::<i64, _>("attempts"), row.get::<i64, _>("jobs")),
        (5, 4)
    );
    drop((sender, stream));
    gateway.stop().await;
}

#[tokio::test]
async fn simultaneous_gateways_share_limit_and_unknown_holds_its_slot_while_other_consumer_runs() {
    let first = device("client-dispatch-first").await;
    let second = device_in(first.store.clone(), "client-dispatch-second").await;
    let a = consumer(&first).await;
    let b = consumer(&first).await;
    limit(&first, &a, 0).await;
    let j1 = queued_for(&first, &a, 3600).await;
    let j2 = queued_for(&second, &a, 3600).await;
    let (g1, g2) = tokio::join!(current_gateway(&first), current_gateway(&second));
    let ((tx1, mut rx1), (tx2, mut rx2)) =
        tokio::join!(negotiated(&first, &g1), negotiated(&second, &g2));
    limit(&first, &a, 1).await;
    let (loser, pending, sender, mut stream, winner, link) = tokio::select! {
        msg=offer(&mut rx1)=>{assert_eq!(job(&msg),j1);(&second,j2,tx2,rx2,msg,(tx1,rx1))}
        msg=offer(&mut rx2)=>{assert_eq!(job(&msg),j2);(&first,j1,tx1,rx1,msg,(tx2,rx2))}
    };
    assert_eq!(occupancy(&first, &a).await, 1);
    assert!(
        tokio::time::timeout(Duration::from_millis(1250), stream.message())
            .await
            .is_err()
    );
    drop(link);
    // Disconnecting an offered lease must not free a slot for a different device.
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let state: String = sqlx::query_scalar(
                "SELECT state FROM worker_execution_attempts WHERE attempt_id=$1",
            )
            .bind(&winner.lease.as_ref().expect("winning lease").attempt_id)
            .fetch_one(first.store.pool())
            .await
            .expect("read outcome after disconnect");
            if state == "unknown" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(45)).await;
        }
    })
    .await
    .expect("uncertain disconnect");
    let other = queued_for(loser, &b, 3600).await;
    let next = offer(&mut stream).await;
    assert_eq!(job(&next), other);
    assert_eq!(occupancy(&first, &a).await, 1);
    limit(&first, &a, 2).await;
    reject(
        &sender,
        &mut stream,
        &next,
        worker::AckResult::ProtocolRejected,
    )
    .await;
    let remaining = offer(&mut stream).await;
    assert_eq!(job(&remaining), pending);
    assert_eq!(occupancy(&first, &a).await, 2);
    limit(&first, &a, 0).await;
    reject(
        &sender,
        &mut stream,
        &remaining,
        worker::AckResult::ProtocolRejected,
    )
    .await;
    assert_eq!(occupancy(&first, &a).await, 1);
    drop((sender, stream));
    tokio::join!(g1.stop(), g2.stop());
}

#[cfg(unix)]
#[tokio::test]
async fn live_prior_gateway_cannot_exceed_migrated_limit_or_reclassify_outstanding_offers() {
    let url =
        std::env::var("ORANGE_DISPATCH_OLD_DATABASE").expect("disposable historical database");
    let exe =
        PathBuf::from(std::env::var_os("ORANGE_DISPATCH_OLD_GATEWAY").expect("schema 92 gateway"));
    let store = Store::connect(&url)
        .await
        .expect("open owned schema-92 database");
    sqlx::migrate::Migrator::with_migrations(
        sqlx::migrate!()
            .iter()
            .filter(|m| m.version <= 92)
            .cloned()
            .collect(),
    )
    .run(store.pool())
    .await
    .expect("original schema 92");
    let old = historical_gateway::HistoricalGateway::start_before_quota(&exe, &url).await;
    let mut devices = Vec::new();
    for cert in [
        "client-dispatch-shared",
        "client-dispatch-first",
        "client-dispatch-second",
        "client-zz",
    ] {
        devices.push(device_in(store.clone(), cert).await);
    }
    let d = &devices[0];
    let a = consumer(d).await;
    let mut offers = Vec::new();
    for target in &devices[..3] {
        let pending = queued_for(target, &a, 3600).await;
        let (tx, mut rx) = prestart_retry::negotiated_at(target, old.port).await;
        let a = offer(&mut rx).await;
        assert_eq!(job(&a), pending);
        offers.push((tx, rx, a));
    }
    let max_token = offers
        .iter()
        .map(|(_, _, a)| a.lease.as_ref().expect("historical lease").fencing_token)
        .max()
        .expect("at least one historical offer");
    store
        .migrate()
        .await
        .expect("migrate while three real leases are occupied");
    assert_eq!(occupancy(d, &a).await, 3);
    let (configured, last): (i32, i64) = sqlx::query_as(
        "SELECT concurrency_limit,last_offer FROM worker_dispatch_owners WHERE owner_id=$1",
    )
    .bind(&a)
    .fetch_one(store.pool())
    .await
    .expect("read backfilled scheduling policy");
    assert_eq!((configured, last as u64), (2, max_token));
    let fourth = queued_for(&devices[3], &a, 3600).await;
    let (tx, mut rx) = prestart_retry::negotiated_at(&devices[3], old.port).await;
    let result = tokio::time::timeout(Duration::from_secs(5), rx.message())
        .await
        .expect("old writer tries to admit excess work");
    assert!(result.is_err(), "old writer must not send an excess offer");
    drop((tx, rx));
    let count: i64 =
        sqlx::query_scalar("SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1")
            .bind(&fourth)
            .fetch_one(store.pool())
            .await
            .expect("count excess assignments");
    assert_eq!(count, 0);
    assert_eq!(occupancy(d, &a).await, 3);
    // Preserve all three historical leases. Raising the quota admits exactly the waiting fourth job.
    limit(d, &a, 4).await;
    let (tx, mut rx) = prestart_retry::negotiated_at(&devices[3], old.port).await;
    let original = offer(&mut rx).await;
    assert_eq!(job(&original), fourth);
    assert_eq!(occupancy(d, &a).await, 4);
    let funds:(i64,i64)=sqlx::query_as("SELECT w.reserved_gift,(SELECT count(*) FROM ledger_transactions t WHERE t.owner_id=w.owner_id AND t.business_key LIKE 'reserve:%') FROM wallets w WHERE w.owner_id=$1")
        .bind(&a).fetch_one(store.pool()).await.expect("read original financial holds");
    assert_eq!(funds, (400, 4));
    drop((tx, rx));
    drop(offers);
    old.stop().await;
    println!(
        "schema92_gateway_after_quota: migrated_occupied=3 default_limit=2 denied_extra=1 unique_holds=4"
    );
}
