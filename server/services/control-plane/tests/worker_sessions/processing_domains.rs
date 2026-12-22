//! Real mTLS and PostgreSQL. Site attestations and device ACK fields are local fixtures.
use super::*;

#[tokio::test]
async fn reviewed_recipient_is_rechecked_before_original_or_duplicate_start_grant() {
    for (cert_name, accept_first) in [("client-dc", false), ("client-dd", true)] {
        let mut d = device(cert_name).await;
        let ops = d.store.clone();
        sqlx::query("UPDATE nodes SET region_id='jp' WHERE node_id=$1")
            .bind(&d.node)
            .execute(ops.pool())
            .await
            .expect("registered processing region");
        sqlx::query("INSERT INTO wallets(owner_id,gift) VALUES($1,1000)")
            .bind(&d.owner)
            .execute(ops.pool())
            .await
            .expect("test credits");
        sqlx::query("SELECT orange_authority.hold($1,0,repeat('a',64))")
            .bind(&d.owner)
            .execute(ops.pool())
            .await
            .expect("fence account before enrollment");
        sqlx::query("INSERT INTO orange_authority.inference_policies VALUES($1,'us',1,'dev',ARRAY['jp'],repeat('b',64))")
            .bind(&d.owner).execute(ops.pool()).await.expect("granted inference recipient domain");
        d.store = Store::connect(
            &std::env::var("ORANGE_INFERENCE_WRITER_DATABASE_URL").expect("private writer URL"),
        )
        .await
        .expect("ordinary application writer");
        let login: String = sqlx::query_scalar("SELECT session_user::text")
            .fetch_one(d.store.pool())
            .await
            .expect("login");
        sqlx::query(
            "SELECT orange_authority.activate($1,0,repeat('a',64),'us',1,$2,repeat('c',64))",
        )
        .bind(&d.owner)
        .bind(login)
        .execute(ops.pool())
        .await
        .expect("admit writer");
        let site = Uuid::new_v4().to_string();
        sqlx::query("INSERT INTO orange_authority.processing_sites VALUES($1::text::uuid,$2,$4,$3,'dev','jp',repeat('d',64),
                    now()-interval '1 second',now()+interval '30 minutes',NULL)")
            .bind(&site).bind(&d.node).bind(&d.fingerprint).bind(&d.owner).execute(ops.pool()).await.expect("fixture site evidence");
        let server = Running::start(&d.store).await;
        let mut client = server
            .client(Some(&d.certificate))
            .await
            .expect("mTLS client");
        let (sender, mut stream) =
            control(&mut client, execution_cases::execution_hello(&d.node, 2))
                .await
                .expect("control");
        let w = welcome(&mut stream).await;
        let marked:bool=sqlx::query_scalar("SELECT m.session_id=s.session_id AND m.session_id=$2 FROM worker_sessions s JOIN worker_inference_route_sessions m USING(node_id) WHERE s.node_id=$1")
            .bind(&d.node).bind(&w.session_id).fetch_one(ops.pool()).await.expect("gateway capability");
        assert!(marked);
        let job = execution_cases::queued_for(&d, &d.owner, 120).await;
        let offer = execution_cases::assignment(&mut stream).await;
        let lease = offer.lease.as_ref().expect("lease");
        assert_eq!(lease.job_id, job);
        let pinned:String=sqlx::query_scalar("SELECT p.evidence_id::text FROM orange_authority.inference_quote_routes p JOIN jobs j USING(quote_id) WHERE j.job_id=$1")
            .bind(&job).fetch_one(ops.pool()).await.expect("original recipient");
        assert_eq!(pinned, site);
        let ack = execution_cases::ack(&offer);
        if accept_first {
            execution_cases::send(&sender, &ack).await;
            assert_eq!(
                execution_cases::start(&mut stream).await.command_id,
                offer.command_id
            );
        }
        sqlx::query("UPDATE orange_authority.processing_sites SET revoked_at=clock_timestamp() WHERE evidence_id=$1::text::uuid")
            .bind(&site).execute(ops.pool()).await.expect("withdraw current site");
        execution_cases::send(&sender, &ack).await;
        execution_cases::refused(&mut stream).await;
        drop(sender);
        drop(stream);
        server.stop().await;
        let (starts,attempts,held,settlement):(i64,i64,i64,String)=sqlx::query_as(
            "SELECT (SELECT count(*) FROM worker_execution_events e JOIN worker_execution_attempts a USING(attempt_id)
                      WHERE a.job_id=j.job_id AND e.kind='start.granted'),
                    (SELECT count(*) FROM worker_execution_attempts a WHERE a.job_id=j.job_id),reserved,settlement_state
               FROM jobs j WHERE job_id=$1")
            .bind(&job).fetch_one(ops.pool()).await.expect("accounting facts");
        assert_eq!(
            (starts, attempts, held, settlement.as_str()),
            (i64::from(accept_first), 1, 100, "pending")
        );
        let state: String =
            sqlx::query_scalar("SELECT state FROM worker_execution_attempts WHERE attempt_id=$1")
                .bind(&lease.attempt_id)
                .fetch_one(ops.pool())
                .await
                .expect("original attempt retained");
        assert_eq!(state, "unknown");
        let quarantines:i64=sqlx::query_scalar("SELECT count(*) FROM worker_execution_events WHERE attempt_id=$1 AND kind='processing_route.withdrawn_unknown'")
            .bind(&lease.attempt_id).fetch_one(ops.pool()).await.expect("durable withdrawal");
        assert_eq!(quarantines, 1);
    }
}
