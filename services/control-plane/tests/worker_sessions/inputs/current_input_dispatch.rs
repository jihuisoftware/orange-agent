//! Real ACL changes, an unrelated policy update, and a deliberately absent delivery pin.
use super::*;
use buyer_dispatch::{buyer, input_connection};
use orange_control_plane::team::TeamStore;
use orange_protocol::team::{ChangeResourceAcl, ResourceAccess};

async fn input_acl(f: &InputFixture, access: Option<ResourceAccess>) {
    let (rid,version):(String,i64)=sqlx::query_as("SELECT r.resource_id,r.acl_version FROM job_inputs i
        JOIN artifacts a USING(artifact_id) JOIN team_resources r USING(resource_id) WHERE i.job_id=$1")
        .bind(&f.job).fetch_one(f.d.store.pool()).await.expect("read original resource");
    change_acl(f, &rid, version, access).await;
}
async fn change_acl(f: &InputFixture, rid: &str, version: i64, access: Option<ResourceAccess>) {
    TeamStore::new(f.d.store.pool().clone())
        .set_acl(
            &f.user,
            &f.owner,
            rid,
            &Uuid::new_v4().to_string(),
            &ChangeResourceAcl {
                user_id: f.user.clone(),
                access,
                expected_acl_version: version,
            },
        )
        .await
        .expect("commit actual ACL change");
}

#[tokio::test]
async fn unavailable_inputs_cannot_block_other_buyers_or_authorize_a_late_start() {
    let d = device("client-dispatch-shared").await;
    let missing = buyer(&d, false).await;
    let revoked = buyer(&d, true).await;
    let stale_acl = buyer(&d, true).await;
    let stale_policy = buyer(&d, true).await;
    let personal = buyer(&d, false).await;
    let team = buyer(&d, true).await;
    let pin = format!("job-input:{}", missing.job);
    let aid: String =
        sqlx::query_scalar("DELETE FROM artifact_pins WHERE reference_id=$1 RETURNING artifact_id")
            .bind(&pin)
            .fetch_one(d.store.pool())
            .await
            .expect("inject missing pin");
    input_acl(&revoked, None).await;
    input_acl(&stale_acl, Some(ResourceAccess::Write)).await;
    let other = TeamStore::new(d.store.pool().clone())
        .register_resource(
            &stale_policy.user,
            &stale_policy.owner,
            "another-resource",
            "thread",
        )
        .await
        .expect("register distinct resource");
    change_acl(
        &stale_policy,
        &other.resource_id,
        other.acl_version,
        Some(ResourceAccess::Read),
    )
    .await;
    let denied = [
        &missing.job,
        &revoked.job,
        &stale_acl.job,
        &stale_policy.job,
    ];
    let (gateway, sender, mut stream) = input_connection(&team).await;
    let first = prestart_retry::offer(&mut stream).await;
    assert_eq!(
        first.lease.as_ref().expect("personal lease").job_id,
        personal.job
    );
    prestart_retry::reject(
        &sender,
        &mut stream,
        &first,
        worker::AckResult::ProtocolRejected,
    )
    .await;
    let second = prestart_retry::offer(&mut stream).await;
    assert_eq!(second.lease.as_ref().expect("team lease").job_id, team.job);
    for job in denied {
        let (attempts,held):(i64,i64)=sqlx::query_as("SELECT (SELECT count(*) FROM worker_execution_attempts WHERE job_id=j.job_id),w.reserved_gift
            FROM jobs j JOIN wallets w USING(owner_id) WHERE j.job_id=$1 AND j.execution_state='queued' AND j.settlement_state='pending'")
            .bind(job).fetch_one(d.store.pool()).await.expect("original unaffected hold");
        assert_eq!((attempts, held), (0, 100));
    }
    sqlx::query("INSERT INTO artifact_pins(artifact_id,reference_id) VALUES($1,$2)")
        .bind(&aid)
        .bind(&pin)
        .execute(d.store.pool())
        .await
        .expect("restore exact original pin");
    prestart_retry::reject(
        &sender,
        &mut stream,
        &second,
        worker::AckResult::ProtocolRejected,
    )
    .await;
    let last = prestart_retry::offer(&mut stream).await;
    assert_eq!(
        last.lease.as_ref().expect("restored input lease").job_id,
        missing.job
    );
    assert_eq!(
        sqlx::query("DELETE FROM artifact_pins WHERE artifact_id=$1 AND reference_id=$2")
            .bind(&aid)
            .bind(&pin)
            .execute(d.store.pool())
            .await
            .expect("lose pin after offer")
            .rows_affected(),
        1
    );
    execution_cases::send(&sender, &execution_cases::ack(&last)).await;
    execution_cases::refused(&mut stream).await;
    let grants:i64=sqlx::query_scalar("SELECT count(*) FROM worker_execution_events e JOIN worker_execution_attempts a USING(attempt_id)
        WHERE a.job_id=$1 AND e.kind='start.granted'").bind(&missing.job).fetch_one(d.store.pool()).await.expect("durable start grants");
    assert_eq!(grants, 0);
    drop((sender, stream));
    gateway.stop().await;
    for f in [missing, revoked, stale_acl, stale_policy, personal, team] {
        f.objects.drain().await.expect("drain storage");
    }
    println!(
        "input_dispatch: unavailable=4 unaffected=2 restored_lease=1 starts_after_input_revocation=0"
    );
}
