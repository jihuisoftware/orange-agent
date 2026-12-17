//! Real mTLS, PostgreSQL and object store. The model response and browser
//! pairing rows are fixtures. No claim of real model timing in this test.
use super::personal_result::{fetch, grant, place};
use super::*;
use serde_json::Value;

async fn status(c: &Case, token: &str, path: &str, generation: &str) -> (u16, Value) {
    let app =
        orange_control_plane::artifacts::http::router(c.f.identity.clone(), c.f.objects.clone());
    let req = axum::http::Request::builder()
        .uri(path)
        .header("authorization", format!("Bearer {token}"))
        .header("x-orange-connection-generation", generation)
        .body(axum::body::Body::empty())
        .expect("request");
    let response = app.oneshot(req).await.expect("request");
    assert_eq!(response.headers()["cache-control"], "no-store");
    let code = response.status().as_u16();
    let bytes = axum::body::to_bytes(response.into_body(), 262144)
        .await
        .expect("bounded");
    let body: Value = serde_json::from_slice(&bytes).expect("JSON");
    if code == 200 {
        let frame: orange_protocol::personal_stream::Observation =
            serde_json::from_slice(&bytes).expect("contract");
        assert!(frame.valid());
        assert_eq!(frame.connection_generation, generation);
        assert_eq!(frame.user_id, c.f.user);
        assert_eq!(frame.owner_id, c.f.owner);
        assert_eq!(frame.job.job_id, c.f.job);
    } else {
        assert!(body.get("job").is_none() && body.get("temporary").is_none());
    }
    (code, body)
}

#[tokio::test]
async fn temporary_prefix_is_fenced_and_never_committed_by_the_preview() {
    let mut c = setup_priced("client-aa").await;
    let pool = c.f.d.store.pool().clone();
    sqlx::query("UPDATE nodes SET region_id='jp' WHERE node_id=$1")
        .bind(&c.f.d.node)
        .execute(&pool)
        .await
        .expect("region");
    let gateway = Running::start_with_output(&c.f.d.store, c.f.objects.clone()).await;
    let (mut connection, mut node, mut journal) = idle(&c, &gateway).await;
    let (_, order) = grant(&c, "text:order", "ot1", &c.f.user, false).await;
    let (_, result) = grant(&c, "text:result", "oy1", &c.f.user, false).await;
    let (grant_id, watch) = grant(&c, "text:stream", "of1", &c.f.user, false).await;
    let (_, expired) = grant(&c, "text:stream", "of1", &c.f.user, true).await;
    let prepared = place(&mut c, &order).await;
    let route = format!(
        "/api/v1/automation/text-stream/orders/{}/jobs/{}",
        prepared.invocation_id, c.f.job
    );
    let committed = format!("{route}/committed");
    let gen1 = Uuid::new_v4().to_string();
    let gen2 = Uuid::new_v4().to_string();
    let (code, queued) = status(&c, &watch, &route, &gen1).await;
    assert_eq!(code, 200, "{queued}");
    assert!(queued["temporary"].is_null());
    assert_eq!(queued["job"]["execution_state"], "queued");
    assert_eq!(status(&c, &watch, &route, "bad").await.0, 422);
    for token in [&order, &result, &expired] {
        assert_eq!(status(&c, token, &route, &gen1).await.0, 401);
    }
    let response = candidate();
    let h = execute_header(&c, &mut connection, &mut node, &mut journal, &response).await;
    let accepted = h.accepted.clone().expect("accepted");
    let attempt = accepted.lease.as_ref().expect("lease").attempt_id.clone();
    let supervisor = journal
        .record(&accepted.command_id)
        .expect("journal")
        .expect("record")
        .grant
        .expect("local grant")
        .supervisor_instance;
    let mut raw = gateway
        .client(Some(&c.f.d.certificate))
        .await
        .expect("mTLS");
    let mut preview = worker::TextPreviewRequest {
        session_id: h.session_id.clone(),
        accepted: h.accepted.clone(),
        supervisor_instance_id: supervisor.clone(),
        version: 1,
        sequence: 0,
        text: String::new(),
    };
    let probe = raw
        .publish_text_preview(preview.clone())
        .await
        .expect("probe")
        .into_inner();
    assert_eq!(probe.attempt_id, attempt);
    assert_eq!(probe.sequence, 0);
    raw.renew_execution(worker::ExecutionRenewalRequest {
        session_id: h.session_id.clone(),
        request_id: Uuid::new_v4().to_string(),
        accepted: h.accepted.clone(),
        sequence: 1,
        supervisor_instance_id: supervisor,
    })
    .await
    .expect("renew");
    preview.sequence = 1;
    preview.text = "Hel".into();
    let mut wrong = preview.clone();
    wrong
        .accepted
        .as_mut()
        .expect("ack")
        .lease
        .as_mut()
        .expect("lease")
        .fencing_token += 1;
    assert!(raw.publish_text_preview(wrong).await.is_err());
    let mut wrong = preview.clone();
    wrong.supervisor_instance_id = "unrelated".into();
    assert!(raw.publish_text_preview(wrong).await.is_err());
    raw.publish_text_preview(preview.clone())
        .await
        .expect("prefix");
    raw.publish_text_preview(preview.clone())
        .await
        .expect("exact duplicate");
    let (code, first) = status(&c, &watch, &route, &gen1).await;
    assert_eq!(code, 200, "{first}");
    assert_eq!(first["attempt"]["id"], attempt);
    assert_eq!(first["temporary"]["text"], "Hel");
    assert_eq!(first["temporary"]["sequence"], "1");
    assert_eq!(first["stream_id"], queued["stream_id"]);
    // A busy provider is not authority to disclose a cached prefix. Release
    // the row between reads, then hold it through both attempts.
    let mut provider = pool.begin().await.expect("provider barrier");
    sqlx::query("SELECT session_id FROM worker_sessions WHERE session_id=$1 FOR UPDATE")
        .bind(&h.session_id)
        .fetch_one(&mut *provider)
        .await
        .expect("worker row");
    let (probe, _) = tokio::join!(status(&c, &watch, &route, &gen1), async {
        tokio::time::sleep(Duration::from_millis(20)).await;
        provider.rollback().await.expect("release barrier");
    });
    assert_eq!(probe.0, 200);
    assert_eq!(probe.1["temporary"]["text"], "Hel");
    let mut provider = pool.begin().await.expect("persistent barrier");
    sqlx::query("SELECT session_id FROM worker_sessions WHERE session_id=$1 FOR UPDATE")
        .bind(&h.session_id)
        .fetch_one(&mut *provider)
        .await
        .expect("worker row");
    let busy = tokio::time::timeout(Duration::from_secs(2), status(&c, &watch, &route, &gen1))
        .await
        .expect("bounded provider check");
    assert_eq!(busy.0, 503);
    provider.rollback().await.expect("unlock provider");
    println!("STREAM_PROVIDER temporary=read persistent=denied");
    assert_eq!(fetch(&c, &watch, &committed, false).await.0, 404);
    let facts:(i64,i64)=sqlx::query_as("SELECT (SELECT count(*) FROM job_response_commits WHERE job_id=$1),(SELECT count(*) FROM job_settlements WHERE job_id=$1)").bind(&c.f.job).fetch_one(&pool).await.expect("facts");
    assert_eq!(facts, (0, 0));
    let mut changed = preview.clone();
    changed.text = "replacement".into();
    assert!(raw.publish_text_preview(changed).await.is_err());
    tokio::time::sleep(Duration::from_millis(100)).await;
    preview.sequence = 2;
    preview.text = "Hell".into();
    // Reproduce contention on a running job, not only on a queued job.
    let mut barrier = pool.begin().await.expect("job barrier");
    sqlx::query("SELECT job_id FROM jobs WHERE job_id=$1 FOR UPDATE")
        .bind(&c.f.job)
        .fetch_one(&mut *barrier)
        .await
        .expect("lock live job");
    let (next, _) = tokio::join!(raw.publish_text_preview(preview.clone()), async {
        tokio::time::sleep(Duration::from_millis(1180)).await;
        barrier.rollback().await.expect("release live job");
    });
    assert_eq!(
        next.expect("next prefix after job contention")
            .into_inner()
            .sequence,
        2
    );
    println!("STREAM_JOB locked_ms=1180 next_sequence=2");
    let (code, second) = status(&c, &watch, &route, &gen2).await;
    assert_eq!(code, 200, "{second}");
    assert_eq!(second["temporary"]["text"], "Hell");
    assert_eq!(second["seq"], first["seq"]);
    assert_eq!(second["temporary"]["sequence"], "2");
    let mut blocked = pool.begin().await.expect("persistent job barrier");
    sqlx::query("SELECT job_id FROM jobs WHERE job_id=$1 FOR UPDATE")
        .bind(&c.f.job)
        .fetch_one(&mut *blocked)
        .await
        .expect("lock live job");
    let mut third = preview.clone();
    third.sequence = 3;
    third.text = "Hello".into();
    let error = tokio::time::timeout(Duration::from_secs(2), raw.publish_text_preview(third))
        .await
        .expect("publisher must finish within worker budget")
        .expect_err("unavailable preview cannot publish");
    assert!(matches!(
        error.code(),
        tonic::Code::DeadlineExceeded | tonic::Code::Unavailable
    ));
    blocked
        .rollback()
        .await
        .expect("release persistent barrier");
    let (code, retained) = status(&c, &watch, &route, &gen2).await;
    assert_eq!(code, 200);
    assert_eq!(retained["temporary"]["sequence"], "2");
    assert_eq!(retained["temporary"]["text"], "Hell");
    println!("STREAM_JOB sustained=denied previous_unchanged=true");
    assert_eq!(
        status(&c, &watch, &route.replace(&c.f.job, "other"), &gen2)
            .await
            .0,
        404
    );
    let other = Uuid::new_v4().to_string();
    sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
        .bind(&other)
        .execute(&pool)
        .await
        .expect("owner");
    sqlx::query(
        "INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES($1,'test',$1,$1)",
    )
    .bind(&other)
    .execute(&pool)
    .await
    .expect("user");
    let (_, unrelated) = grant(&c, "text:stream", "of1", &other, false).await;
    assert_eq!(status(&c, &unrelated, &route, &gen1).await.0, 404);
    sqlx::query("UPDATE personal_job_grants SET revoked=true WHERE grant_id=$1::text::uuid")
        .bind(&grant_id)
        .execute(&pool)
        .await
        .expect("revoke");
    assert_eq!(status(&c, &watch, &route, &gen2).await.0, 401);
    let (_, fresh) = grant(&c, "text:stream", "of1", &c.f.user, false).await;
    raw.commit_output(tokio_stream::iter(output_frames(&h, &response)))
        .await
        .expect("normal commit");
    assert!(raw.publish_text_preview(preview).await.is_err());
    let (code, last) = status(&c, &fresh, &route, &gen2).await;
    assert_eq!(code, 200, "{last}");
    assert_eq!(last["job"]["execution_state"], "succeeded");
    assert!(last["temporary"].is_null());
    assert!(
        last["seq"]
            .as_str()
            .expect("seq")
            .parse::<i64>()
            .expect("integer")
            > first["seq"]
                .as_str()
                .expect("seq")
                .parse::<i64>()
                .expect("integer")
    );
    assert_eq!(fetch(&c, &result, &committed, false).await.0, 401);
    assert_eq!(
        fetch(&c, &fresh, &committed, false).await.1["text"],
        "Hello"
    );
    let source:String=sqlx::query_scalar("SELECT u.upload_id FROM result_source_bindings b JOIN artifact_uploads u USING(artifact_id) WHERE b.job_id=$1 AND u.owner_id=$2")
        .bind(&c.f.job).bind(&c.f.owner).fetch_one(&pool).await.expect("source");
    c.f.objects
        .delete(&c.f.actor, &c.f.owner, &source)
        .await
        .expect("delete source");
    assert_eq!(fetch(&c, &fresh, &committed, false).await.0, 403);
    connection.close();
    drop(raw);
    gateway.stop().await;
    c.meter.shutdown().await.expect("meter");
    println!(
        "personal_stream previews=2 duplicate=deduplicated precommit_charges=0 wrong_fence=denied changed_prefix=denied expired=denied foreign=denied revoked=denied committed=verified deleted_source=denied"
    );
}
