//! Original submitter authorization and real reassignment provenance through the standalone HTTP API.
use super::*;
use orange_protocol::job_events::JobAttemptHistory;
use std::collections::BTreeSet;

async fn get(url: &str, headers: &axum::http::HeaderMap) -> (u16, serde_json::Value) {
    let response = reqwest::Client::new()
        .get(url)
        .headers(headers.clone())
        .send()
        .await
        .expect("live attempt history");
    assert_eq!(response.headers()["cache-control"], "no-store");
    let status = response.status().as_u16();
    (status, response.json().await.expect("JSON projection"))
}

async fn read(url: &str, f: &InputFixture) -> JobAttemptHistory {
    let (status, body) = get(url, &f.headers).await;
    assert_eq!(status, 200, "{body}");
    let value: JobAttemptHistory = serde_json::from_value(body).expect("closed attempt projection");
    assert_eq!(value.job_id, f.job);
    value
}

#[tokio::test]
async fn three_real_offers_remain_scoped_after_reconnect_deletion_and_membership_revocation() {
    let f = setup_model_scope(
        "client-history-submitter",
        &"b".repeat(64),
        &"c".repeat(64),
        "private-attempt-input-canary".into(),
        32,
        true,
    )
    .await;
    let other = setup("client-history-other").await;
    let origin = std::env::var("ORANGE_TEST_ATTEMPT_API").expect("standalone API origin");
    let url = format!("{origin}/api/v1/owners/{}/jobs/{}/attempts", f.owner, f.job);
    assert!(read(&url, &f).await.attempts.is_empty());
    assert_eq!(get(&url, &axum::http::HeaderMap::new()).await.0, 401);
    assert_eq!(
        get(&format!("{url}?submitter_id={}", f.user), &f.headers)
            .await
            .0,
        422
    );
    sqlx::query(
        "INSERT INTO memberships(organization_id,user_id,role,active) VALUES($1,$2,'admin',TRUE)",
    )
    .bind(&f.owner)
    .bind(&other.user)
    .execute(f.d.store.pool())
    .await
    .expect("separate administrator in same organization");
    assert_eq!(get(&url, &other.headers).await.0, 404);
    bind(&f).await;
    let server = Running::start_with_input(&f.d.store, Some(f.objects.reader())).await;
    let mut client = server.client(Some(&f.d.certificate)).await.expect("mTLS");
    let mut greeting = hello(&f.d.node);
    if let Some(worker_frame::Body::Hello(h)) = &mut greeting.body {
        h.node_control_version = 2;
        h.execution_control_version = 2;
        h.rejection_receipts_version = 1;
        h.input_artifacts_version = 1;
    }
    let (sender, mut stream) = control(&mut client, greeting)
        .await
        .expect("control stream");
    assert!(welcome(&mut stream).await.busy_retry_supported);
    let mut seen = Vec::new();
    for number in 1..=3 {
        let frame = tokio::time::timeout(Duration::from_secs(14), stream.message())
            .await
            .expect("offer deadline")
            .expect("valid stream")
            .expect("assigned");
        let Some(server_frame::Body::Assignment(a)) = frame.body else {
            panic!("expected one assignment")
        };
        let lease = a.lease.as_ref().expect("real lease");
        let history = read(&url, &f).await;
        let last = history.attempts.last().expect("visible in-flight offer");
        assert_eq!(last.number, number);
        assert_eq!(last.state, "offered");
        assert_eq!(last.attempt_id, lease.attempt_id);
        assert!(last.prestart_outcome.is_none() && last.retry_not_before.is_none());
        let ack = worker::Acknowledge {
            command_id: a.command_id,
            payload_digest: a.payload_digest,
            lease: a.lease.clone(),
            result: worker::AckResult::ResourceRejected as i32,
            transient_capacity: true,
            ..Default::default()
        };
        execution_cases::send(&sender, &ack).await;
        let response = stream
            .message()
            .await
            .expect("negative ACK")
            .expect("receipt frame");
        assert!(matches!(
            response.body,
            Some(server_frame::Body::RejectionReceipt(_))
        ));
        seen.push(lease.attempt_id.clone());
        let history = read(&url, &f).await;
        assert_eq!(
            history
                .attempts
                .iter()
                .map(|a| a.attempt_id.as_str())
                .collect::<Vec<_>>(),
            seen.iter().map(String::as_str).collect::<Vec<_>>()
        );
        let last = history.attempts.last().expect("updated rejection");
        assert_eq!(last.state, "rejected");
        assert_eq!(
            last.prestart_outcome.as_deref(),
            Some(if number < 3 {
                "retry_capacity"
            } else {
                "capacity_exhausted"
            })
        );
        assert_eq!(last.retry_not_before.is_some(), number < 3);
    }
    drop(sender);
    drop(stream);
    server.stop().await;
    let (status, body) = get(&url, &f.headers).await;
    assert_eq!(status, 200);
    let rows = body["attempts"].as_array().expect("durable attempts");
    for row in rows {
        assert_eq!(
            row.as_object()
                .expect("metadata")
                .keys()
                .map(String::as_str)
                .collect::<BTreeSet<_>>(),
            BTreeSet::from([
                "attempt_id",
                "number",
                "state",
                "offered_at",
                "prestart_outcome",
                "retry_not_before"
            ])
        );
    }
    assert_eq!(delete_input(&f).await.0, axum::http::StatusCode::OK);
    assert_eq!(get(&url, &f.headers).await, (200, body));
    sqlx::query("UPDATE memberships SET active=false WHERE organization_id=$1 AND user_id=$2")
        .bind(&f.owner)
        .bind(&f.user)
        .execute(f.d.store.pool())
        .await
        .expect("revoke submitter membership");
    assert_eq!(get(&url, &f.headers).await.0, 403);
    assert_eq!(get(&url, &other.headers).await.0, 404);
    f.objects.drain().await.expect("drain local store");
}
