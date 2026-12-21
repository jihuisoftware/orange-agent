//! Stateless, bounded latest-value subscription for a single approved order.
//! The durable cursor names a Job event stream. It never numbers ephemeral bytes.
use super::*;
use crate::auth::routes::text_stream_access;
use crate::telemetry::StreamRead;
use orange_protocol::{
    personal_result::result_id,
    personal_stream::{Attempt, Observation},
};
use std::time::Duration;

pub(super) fn routes() -> Router<Api> {
    Router::new().route(
        "/api/v1/automation/text-stream/orders/{invocation}/jobs/{job}",
        get(observe),
    )
}

fn generation(headers: &HeaderMap) -> Result<String, Error> {
    let mut values = headers.get_all("x-orange-connection-generation").iter();
    let raw = values
        .next()
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let id = uuid::Uuid::parse_str(raw).map_err(|_| ArtifactError::Invalid)?;
    if values.next().is_some()
        || id.to_string() != raw
        || id.get_version_num() != 4
        || id.get_variant() != uuid::Variant::RFC4122
    {
        return Err(ArtifactError::Invalid.into());
    }
    Ok(raw.to_owned())
}

async fn observe(
    State(api): State<Api>,
    headers: HeaderMap,
    Path((invocation, job)): Path<(String, String)>,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
    method: axum::http::Method,
) -> Response {
    bounded(read_with_reauthorization(
        &api,
        &headers,
        &invocation,
        &job,
        query,
        method,
    ))
    .await
}

async fn bounded(read: impl std::future::Future<Output = Result<Response, Error>>) -> Response {
    // One deadline covers all transactions, including grant lookup. Leave
    // headroom for transport inside the desktop's two-second GET timeout.
    match tokio::time::timeout(Duration::from_millis(1500), read).await {
        Err(_) => unavailable(StreamRead::Deadline),
        Ok(Err(e)) if e.0 == StatusCode::SERVICE_UNAVAILABLE => {
            tagged(e.into_response(), StreamRead::OtherUnavailable)
        }
        Ok(result) => result.into_response(),
    }
}

fn tagged(mut response: Response, outcome: StreamRead) -> Response {
    response.extensions_mut().insert(outcome);
    response
}

fn unavailable(outcome: StreamRead) -> Response {
    tagged(
        Error::from(ArtifactError::Unavailable).into_response(),
        outcome,
    )
}

async fn read_with_reauthorization(
    api: &Api,
    headers: &HeaderMap,
    invocation: &str,
    job: &str,
    query: Option<String>,
    method: axum::http::Method,
) -> Result<Response, Error> {
    let mut guard = text_stream_access(&api.identity, headers).await?;
    if method != axum::http::Method::GET
        || query.is_some()
        || !result_id(invocation)
        || !result_id(job)
    {
        return Err(ArtifactError::Invalid.into());
    }
    let connection_generation = generation(headers)?;
    // Provider heartbeats can race the final NOWAIT check. Drop every lock
    // before retrying and re-authorize the entire read, including its input.
    // Never retry a job lock timeout, a write, or a failed authentication.
    // A 70 ms heartbeat can still own the row after the first wait. Permit
    // one further read, while keeping persistent contention fail-closed.
    let mut backoff = [35, 75].into_iter();
    let mut retried = false;
    loop {
        match snapshot(api, guard, invocation, job, &connection_generation).await? {
            Snapshot::Ready(response) if retried => {
                return Ok(tagged(response, StreamRead::ProviderRecovered));
            }
            Snapshot::Ready(response) => return Ok(response),
            Snapshot::JobLocked => return Ok(unavailable(StreamRead::JobLockTimeout)),
            Snapshot::ProviderLocked => (),
        }
        let Some(delay) = backoff.next() else {
            return Ok(unavailable(StreamRead::ProviderBusy));
        };
        tokio::time::sleep(Duration::from_millis(delay)).await;
        guard = match text_stream_access(&api.identity, headers).await {
            Ok(guard) => guard,
            Err(e @ (AuthError::Unauthenticated | AuthError::Forbidden)) => {
                return Ok(tagged(
                    Error::from(e).into_response(),
                    StreamRead::ReauthorizationDenied,
                ));
            }
            Err(e) => return Err(e.into()),
        };
        retried = true;
    }
}

enum Snapshot {
    Ready(Response),
    JobLocked,
    ProviderLocked,
}

fn lock_denied(e: &sqlx::Error) -> bool {
    e.as_database_error().and_then(|db| db.code()).as_deref() == Some("55P03")
}

async fn snapshot(
    api: &Api,
    mut guard: crate::auth::users::UserSessionGuard,
    invocation: &str,
    job: &str,
    connection_generation: &str,
) -> Result<Snapshot, Error> {
    let user = guard.view().user_id.clone();
    let owner = guard.view().personal_owner_id.clone();
    let tx = guard.transaction();
    let row=sqlx::query("SELECT j.* FROM jobs j JOIN personal_text_approvals p
        ON p.job_id=j.job_id AND p.quote_id=j.quote_id WHERE j.owner_id=$1 AND j.submitting_user_id=$2
        AND j.invocation_id=$3 AND j.job_id=$4 FOR SHARE OF j")
        .bind(&owner).bind(&user).bind(invocation).bind(job)
        .fetch_optional(&mut **tx).await;
    let row = match row {
        Ok(Some(row)) => row,
        Ok(None) => return Err(ArtifactError::NotFound.into()),
        Err(e) if lock_denied(&e) => return Ok(Snapshot::JobLocked),
        Err(e) => return Err(ArtifactError::Database(e).into()),
    };
    authority::personal_output_source(tx, job).await?;
    let view = crate::store::job_view(&row).map_err(|_| ArtifactError::Integrity)?;
    let revision: i64 = row
        .try_get("state_revision")
        .map_err(ArtifactError::Database)?;
    let (stream_id, seq): (String, i64) = sqlx::query_as(
        "SELECT stream_id,next_seq-1 FROM event_streams
        WHERE entity_kind='job' AND entity_id=$1 AND owner_id=$2 FOR SHARE",
    )
    .bind(job)
    .bind(&owner)
    .fetch_one(&mut **tx)
    .await
    .map_err(ArtifactError::Database)?;
    let latest: Option<(String, i16, String, String)> = sqlx::query_as(
        "SELECT attempt_id,attempt_number,state,session_id FROM worker_execution_attempts
         WHERE job_id=$1 ORDER BY attempt_number DESC LIMIT 1 FOR SHARE",
    )
    .bind(job)
    .fetch_optional(&mut **tx)
    .await
    .map_err(ArtifactError::Database)?;
    let mut temporary = None;
    let mut attempt = None;
    if let Some((id, number, state, session)) = latest {
        if state == "started" && view.execution_state == "running" {
            // Never trust a buffered value as authority. Recheck current source
            // and provider binding after any wait for the job lock.
            inputs::check_input_in(tx, job)
                .await?
                .ok_or(ArtifactError::Forbidden)?;
            let live=sqlx::query("SELECT 1 FROM worker_execution_attempts a
                JOIN worker_sessions s ON s.node_id=a.node_id AND s.session_id=a.session_id AND s.connection_epoch=a.connection_epoch
                JOIN nodes n ON n.node_id=s.node_id AND n.policy_generation=a.policy_generation AND n.state='online'
                JOIN worker_credentials c ON c.certificate_sha256=s.certificate_sha256 AND c.node_id=n.node_id
                JOIN users u ON u.user_id=c.enrollment_user_id AND u.personal_owner_id=n.owner_id AND u.active
                JOIN owners o ON o.owner_id=n.owner_id AND o.state='active'
                JOIN jobs j ON j.job_id=a.job_id JOIN quote_execution_plans p ON p.quote_id=j.quote_id
                WHERE a.attempt_id=$1 AND a.job_id=$2 AND a.state='started' AND c.active AND c.not_before<=clock_timestamp()
                AND LEAST(s.expires_at,a.lease_expires_at,c.expires_at,p.job_deadline)>clock_timestamp()
                AND worker_control_path_allowed(s.node_id,s.session_id,s.certificate_sha256)
                FOR SHARE OF s,n,c,u,o NOWAIT")
                .bind(&id).bind(job).fetch_optional(&mut **tx).await;
            let live = match live {
                Ok(row) => row,
                Err(e) if lock_denied(&e) => return Ok(Snapshot::ProviderLocked),
                Err(e) => return Err(ArtifactError::Database(e).into()),
            };
            if live.is_some() {
                temporary = api.store.inner.previews.get(&id, &session);
            }
        }
        attempt = Some(Attempt {
            id,
            number: u16::try_from(number).map_err(|_| ArtifactError::Integrity)?,
            state,
        });
    }
    let value = Observation {
        user_id: user,
        owner_id: owner,
        connection_generation: connection_generation.to_owned(),
        stream_id,
        seq: seq.to_string(),
        job_version: revision.to_string(),
        job: view,
        attempt,
        temporary,
    };
    if !value.valid() {
        return Err(ArtifactError::Integrity.into());
    }
    let response = private(Json(value).into_response());
    guard.finish().await?;
    Ok(Snapshot::Ready(response))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn deadline_cancels_a_stalled_stream_read_without_disclosing_content() {
        let start = std::time::Instant::now();
        let response =
            tokio::time::timeout(Duration::from_secs(2), bounded(std::future::pending()))
                .await
                .expect("finish inside the client deadline");
        assert!(start.elapsed() >= Duration::from_millis(1500));
        assert_eq!(response.status(), StatusCode::SERVICE_UNAVAILABLE);
        assert_eq!(
            response.extensions().get::<StreamRead>(),
            Some(&StreamRead::Deadline)
        );
        assert_eq!(response.headers()["cache-control"], "no-store");
        let body = axum::body::to_bytes(response.into_body(), 4096)
            .await
            .expect("bounded body");
        let failure: serde_json::Value = serde_json::from_slice(&body).expect("public error");
        assert!(failure.get("job").is_none() && failure.get("temporary").is_none());
        assert!(!body.windows(b"deadline".len()).any(|w| w == b"deadline"));
    }
}
