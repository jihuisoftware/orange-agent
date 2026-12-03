//! Real mTLS control sessions and database transactions; the test Worker does not load a model.
use super::*;
use buyer_dispatch::{buyer, input_at, input_connection, input_gateway};
type Tx = mpsc::Sender<worker::WorkerFrame>;
type Rx = Streaming<worker::ServerFrame>;

async fn organization(d: &Device, user: &str) -> String {
    let org = Uuid::new_v4().to_string();
    let pool = d.store.pool();
    sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
        .bind(&org)
        .execute(pool)
        .await
        .expect("team payer");
    sqlx::query("INSERT INTO wallets(owner_id,gift) VALUES($1,10000)")
        .bind(&org)
        .execute(pool)
        .await
        .expect("isolated development credit");
    sqlx::query(
        "INSERT INTO organizations(organization_id,name) VALUES($1,'model execution fixture')",
    )
    .bind(&org)
    .execute(pool)
    .await
    .expect("organization");
    sqlx::query("INSERT INTO memberships(organization_id,user_id,role) VALUES($1,$2,'owner')")
        .bind(&org)
        .bind(user)
        .execute(pool)
        .await
        .expect("actual membership");
    org
}
async fn team_order(d: &Device, user: &str, org: &str, purpose: InvocationPurpose) -> InputFixture {
    let f = setup_input_for_customer(
        d.clone(),
        &"b".repeat(64),
        &"c".repeat(64),
        "bounded model execution".into(),
        32,
        InputAdmission {
            organization: true,
            meter: None,
            deadline_seconds: 3600,
        },
        Some((org.to_owned(), user.to_owned(), purpose)),
    )
    .await;
    bind(&f).await;
    f
}
async fn occupancy(d: &Device, kind: &str, id: &str) -> i64 {
    let (accounted,actual):(i64,i64)=sqlx::query_as("SELECT s.occupied,(SELECT count(*) FROM jobs j JOIN worker_execution_attempts a USING(job_id)
        WHERE a.state IN ('offered','started','unknown') AND ((s.subject_kind='user' AND s.user_id=j.submitting_user_id) OR
        (s.subject_kind='legacy_owner' AND j.submitting_user_id IS NULL AND j.owner_id=s.legacy_owner_id)))
        FROM worker_dispatch_subjects s WHERE s.subject_kind=$1 AND s.subject_id=$2")
        .bind(kind).bind(id).fetch_one(d.store.pool()).await.expect("reconcile occupied slots with authoritative attempts");
    assert_eq!(accounted, actual);
    accounted
}
async fn owner_occupancy(d: &Device, owner: &str) -> i64 {
    sqlx::query_scalar("SELECT occupied FROM worker_dispatch_owners WHERE owner_id=$1")
        .bind(owner)
        .fetch_one(d.store.pool())
        .await
        .expect("owner slots")
}
fn job(a: &worker::Assignment) -> &str {
    &a.lease.as_ref().expect("leased job").job_id
}
async fn reject(tx: &Tx, rx: &mut Rx, a: &worker::Assignment) {
    let ack = worker::Acknowledge {
        command_id: a.command_id.clone(),
        payload_digest: a.payload_digest.clone(),
        lease: a.lease.clone(),
        result: worker::AckResult::ProtocolRejected as i32,
        ..Default::default()
    };
    execution_cases::send(tx, &ack).await;
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            match rx
                .message()
                .await
                .expect("refusal acknowledgement")
                .expect("stream")
                .body
                .expect("typed frame")
            {
                server_frame::Body::Assignment(replay) => {
                    assert_eq!(replay.lease, a.lease);
                    assert_eq!(replay.payload_digest, a.payload_digest);
                }
                server_frame::Body::RejectionReceipt(receipt) => {
                    assert_eq!(receipt.lease, a.lease);
                    assert_eq!(receipt.result, ack.result);
                    break;
                }
                _ => panic!("unexpected response to prestart refusal"),
            }
        }
    })
    .await
    .expect("rejection deadline");
}
async fn uncertain(d: &Device, a: &worker::Assignment) {
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let state: String = sqlx::query_scalar(
                "SELECT state FROM worker_execution_attempts WHERE attempt_id=$1",
            )
            .bind(&a.lease.as_ref().expect("lease").attempt_id)
            .fetch_one(d.store.pool())
            .await
            .expect("read attempt");
            if state == "unknown" {
                break;
            }
            tokio::time::sleep(Duration::from_millis(40)).await;
        }
    })
    .await
    .expect("observe disconnected lease");
}
#[tokio::test]
async fn one_user_cannot_exceed_two_leases_across_three_payers_and_competing_gateways() {
    let d1 = device("client-aa").await;
    let d2 = device_in(d1.store.clone(), "client-ab").await;
    let d3 = device_in(d1.store.clone(), "client-ac").await;
    let a = buyer(&d1, false).await;
    let org2 = organization(&d2, &a.user).await;
    let org3 = organization(&d3, &a.user).await;
    let b = team_order(&d2, &a.user, &org2, InvocationPurpose::Summary).await;
    let c = team_order(&d3, &a.user, &org3, InvocationPurpose::Title).await;
    let other_b = buyer(&d2, false).await;
    let other_c = buyer(&d3, false).await;
    sqlx::query("UPDATE worker_dispatch_owners SET concurrency_limit=0 WHERE owner_id IN ($1,$2)")
        .bind(&other_b.owner)
        .bind(&other_c.owner)
        .execute(d1.store.pool())
        .await
        .expect("queue across both competing nodes");
    let (g1, t1, mut r1) = input_connection(&a).await;
    let first = prestart_retry::offer(&mut r1).await;
    assert_eq!(job(&first), a.job);
    let ((g2, t2, mut r2), (g3, t3, mut r3)) =
        tokio::join!(input_connection(&b), input_connection(&c));
    let (winner, wt, mut wr, lt, mut lr, queued, other) = tokio::select! {
        offer=prestart_retry::offer(&mut r2)=>{assert_eq!(job(&offer),b.job);(offer,t2,r2,t3,r3,&c,&other_c)}
        offer=prestart_retry::offer(&mut r3)=>{assert_eq!(job(&offer),c.job);(offer,t3,r3,t2,r2,&b,&other_b)}
    };
    assert_eq!(occupancy(&d1, "user", &a.user).await, 2);
    drop((t1, r1));
    uncertain(&d1, &first).await;
    assert_eq!(occupancy(&d1, "user", &a.user).await, 2);
    sqlx::query("UPDATE worker_dispatch_owners SET concurrency_limit=2 WHERE owner_id=$1")
        .bind(&other.owner)
        .execute(d1.store.pool())
        .await
        .expect("other user ready");
    let unrelated = prestart_retry::offer(&mut lr).await;
    assert_eq!(job(&unrelated), other.job);
    reject(&wt, &mut wr, &winner).await;
    assert_eq!(occupancy(&d1, "user", &a.user).await, 1);
    reject(&lt, &mut lr, &unrelated).await;
    let resumed = prestart_retry::offer(&mut lr).await;
    assert_eq!(job(&resumed), queued.job);
    assert_eq!(occupancy(&d1, "user", &a.user).await, 2);
    let holds:i64=sqlx::query_scalar("SELECT count(*) FROM jobs j JOIN ledger_transactions t ON t.business_key='reserve:'||j.job_id
        WHERE j.submitting_user_id=$1").bind(&a.user).fetch_one(d1.store.pool()).await.expect("original holds");
    assert_eq!(holds, 3);
    let purposes: Vec<String> = sqlx::query_scalar(
        "SELECT DISTINCT purpose FROM jobs WHERE submitting_user_id=$1 ORDER BY purpose",
    )
    .bind(&a.user)
    .fetch_all(d1.store.pool())
    .await
    .expect("actual primary and auxiliary purposes");
    assert_eq!(purposes, ["primary", "summary", "title"]);

    drop((wt, wr, lt, lr));
    tokio::join!(g1.stop(), g2.stop(), g3.stop());
    for f in [a, b, c, other_b, other_c] {
        f.objects.drain().await.expect("drain storage");
    }
    println!(
        "model_user_slots: payers=3 user_limit=2 unknown_occupied=1 unrelated_served=1 original_holds=3 auxiliary_purposes=2"
    );
}

#[tokio::test]
async fn ten_organization_slots_limit_legacy_jobs_and_confirmed_rejection_reopens_only_one() {
    let head = device("client-ad").await;
    let f = buyer(&head, false).await;
    let team = organization(&head, &f.user).await;
    sqlx::query("UPDATE worker_dispatch_owners SET concurrency_limit=20 WHERE owner_id=$1")
        .bind(&team)
        .execute(head.store.pool())
        .await
        .expect("larger operational allowance");
    let mut nodes = Vec::new();
    for cert in [
        "client-ae",
        "client-af",
        "client-ag",
        "client-ah",
        "client-ai",
        "client-aj",
        "client-ak",
        "client-al",
        "client-am",
        "client-an",
        "client-ao",
    ] {
        let d = device_in(head.store.clone(), cert).await;
        let id = execution_cases::queued_for(&d, &team, 3600).await;
        nodes.push((d, id));
    }
    let other = organization(&head, &f.user).await;
    let fallback = execution_cases::queued_for(&nodes[10].0, &other, 3600).await;
    let g = input_gateway(&f).await;
    for (d, id) in &nodes[..9] {
        let (tx, mut rx) = prestart_retry::negotiated_at(d, g.port).await;
        let a = prestart_retry::offer(&mut rx).await;
        assert_eq!(job(&a), id);
        drop((tx, rx));
        uncertain(d, &a).await;
    }
    // Hold the fallback until the tenth original tenant offer has committed.
    sqlx::query("UPDATE worker_dispatch_owners SET concurrency_limit=0 WHERE owner_id=$1")
        .bind(&other)
        .execute(head.store.pool())
        .await
        .expect("pause fallback");
    let (t10, mut r10) = prestart_retry::negotiated_at(&nodes[9].0, g.port).await;
    let tenth = prestart_retry::offer(&mut r10).await;
    assert_eq!(job(&tenth), nodes[9].1);
    assert_eq!(owner_occupancy(&head, &team).await, 10);
    sqlx::query("UPDATE worker_dispatch_owners SET concurrency_limit=2 WHERE owner_id=$1")
        .bind(&other)
        .execute(head.store.pool())
        .await
        .expect("release fallback");
    let (tx, mut rx) = prestart_retry::negotiated_at(&nodes[10].0, g.port).await;
    let eleventh = prestart_retry::offer(&mut rx).await;
    assert_eq!(job(&eleventh), fallback);
    assert_eq!(occupancy(&head, "legacy_owner", &team).await, 10);
    reject(&t10, &mut r10, &tenth).await;
    reject(&tx, &mut rx, &eleventh).await;
    let next = prestart_retry::offer(&mut rx).await;
    assert_eq!(job(&next), nodes[10].1);
    assert_eq!(owner_occupancy(&head, &team).await, 10);
    assert_eq!(occupancy(&head, "user", &f.user).await, 0);
    drop((tx, rx, t10, r10));
    g.stop().await;
    f.objects.drain().await.expect("fixture storage");
    println!(
        "model_org_slots: organization_limit=10 configured_owner_limit=20 unknown_occupied=9 unrelated_served=1"
    );
}

#[tokio::test]
async fn upgrading_schema95_keeps_over_limit_live_work_and_fences_its_still_running_gateway() {
    let url = std::env::var("ORANGE_SUBJECT_OLD_DATABASE").expect("historical owned database");
    let exe = PathBuf::from(
        std::env::var_os("ORANGE_SUBJECT_OLD_GATEWAY").expect("real earlier gateway"),
    );
    let store = Store::connect(&url).await.expect("old store");
    sqlx::migrate::Migrator::with_migrations(
        sqlx::migrate!()
            .iter()
            .filter(|m| m.version <= 95)
            .cloned()
            .collect(),
    )
    .run(store.pool())
    .await
    .expect("schema 95");
    let first = device_in(store.clone(), "client-aa").await;
    let a = buyer(&first, false).await;
    let old =
        historical_gateway::HistoricalGateway::start_before_subject_limit(&exe, &url, &a.root)
            .await;
    let mut orders = vec![a];
    let user = orders[0].user.clone();
    for cert in ["client-ab", "client-ac", "client-ad"] {
        let d = device_in(store.clone(), cert).await;
        let team = organization(&d, &user).await;
        orders.push(team_order(&d, &user, &team, InvocationPurpose::Primary).await);
    }
    for f in &orders[..3] {
        let (tx, mut stream) = input_at(f, old.port).await;
        let offer = prestart_retry::offer(&mut stream).await;
        assert_eq!(job(&offer), f.job);
        drop((tx, stream));
        uncertain(&f.d, &offer).await;
    }
    let legacy_node = device_in(store.clone(), "client-ae").await;
    let org = organization(&legacy_node, &user).await;
    let legacy_job = execution_cases::queued_for(&legacy_node, &org, 3600).await;
    let (tx, mut rx) = prestart_retry::negotiated_at(&legacy_node, old.port).await;
    let offer = prestart_retry::offer(&mut rx).await;
    assert_eq!(job(&offer), legacy_job);
    drop((tx, rx));
    uncertain(&legacy_node, &offer).await;
    store
        .migrate()
        .await
        .expect("backfill on original live deployment");
    assert_eq!(occupancy(&first, "user", &user).await, 3);
    assert_eq!(occupancy(&first, "legacy_owner", &org).await, 1);
    let (tx, mut rx) = input_at(&orders[3], old.port).await;
    let err = tokio::time::timeout(Duration::from_secs(7), rx.message())
        .await
        .expect("old gateway admission deadline")
        .expect_err("database must fence excess offer");
    assert_eq!(err.code(), tonic::Code::Unavailable);
    let excess: i64 =
        sqlx::query_scalar("SELECT count(*) FROM worker_execution_attempts WHERE job_id=$1")
            .bind(&orders[3].job)
            .fetch_one(store.pool())
            .await
            .expect("count refused attempts");
    assert_eq!(excess, 0);
    assert_eq!(owner_occupancy(&first, &orders[3].owner).await, 0);
    assert_eq!(occupancy(&first, "user", &user).await, 3);
    drop((tx, rx));
    old.stop().await;
    for f in orders {
        f.objects.drain().await.expect("old storage");
    }
    println!("model_limit_upgrade: old_schema=95 attributed=3 unattributed=1 excess_offers=0");
}
