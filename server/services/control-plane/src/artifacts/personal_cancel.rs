//! A dedicated, expiring personal grant. A review never cancels work. A
//! mutation requires the reviewed revision and an explicit user decision.
use super::*;
use crate::{
    auth::{routes::text_cancel_access, users::UserSessionGuard},
    job_revision::Expected,
    store::{Store, StoreError},
};
use axum::{
    extract::{RawQuery, rejection::JsonRejection},
    routing::post,
};
use orange_protocol::personal_result::result_id;

pub(super) fn routes() -> Router<Api> {
    Router::new()
        .route(
            "/api/v1/automation/text-cancel/orders/{invocation}/jobs/{job}",
            get(review),
        )
        .route(
            "/api/v1/automation/text-cancel/orders/{invocation}/jobs/{job}/cancel",
            post(cancel),
        )
        .layer(DefaultBodyLimit::max(4096))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Decision {
    user_id: String,
    owner_id: String,
    consent: String,
}

fn problem(err: StoreError) -> Error {
    match err {
        StoreError::StaleJobVersion => Error(StatusCode::PRECONDITION_FAILED, "STALE_JOB_VERSION"),
        StoreError::Forbidden => ArtifactError::Forbidden.into(),
        StoreError::NotFound => ArtifactError::NotFound.into(),
        StoreError::Invalid => ArtifactError::Invalid.into(),
        StoreError::Conflict => Error(StatusCode::CONFLICT, "IDEMPOTENCY_CONFLICT"),
        StoreError::InvalidTransition => Error(StatusCode::CONFLICT, "CANCELLATION_REJECTED"),
        _ => ArtifactError::Unavailable.into(),
    }
}

async fn inspect(
    mut guard: UserSessionGuard,
    invocation: &str,
    job: &str,
) -> Result<Response, Error> {
    let user = guard.view().user_id.clone();
    let owner = guard.view().personal_owner_id.clone();
    let row=sqlx::query("SELECT j.* FROM jobs j JOIN personal_text_approvals p
        ON p.job_id=j.job_id AND p.quote_id=j.quote_id
        WHERE j.owner_id=$1 AND j.submitting_user_id=$2 AND j.invocation_id=$3 AND j.job_id=$4 FOR SHARE OF j")
        .bind(&owner).bind(&user).bind(invocation).bind(job)
        .fetch_optional(&mut **guard.transaction()).await.map_err(ArtifactError::Database)?
        .ok_or(ArtifactError::NotFound)?;
    let version: i64 = row
        .try_get("state_revision")
        .map_err(ArtifactError::Database)?;
    let view = crate::store::job_view(&row).map_err(problem)?;
    let output = Json(
        serde_json::json!({"user_id":user,"owner_id":owner,"version":version.to_string(),"job":view}),
    );
    // No commit or body on grant expiry while waiting for budget, wallet or job locks.
    guard.finish().await?;
    Ok(private(output.into_response()))
}

async fn review(
    State(api): State<Api>,
    headers: HeaderMap,
    Path((invocation, job)): Path<(String, String)>,
    RawQuery(query): RawQuery,
    method: axum::http::Method,
) -> Result<Response, Error> {
    if !result_id(&invocation)
        || !result_id(&job)
        || query.is_some()
        || method != axum::http::Method::GET
    {
        return Err(ArtifactError::Invalid.into());
    }
    inspect(
        text_cancel_access(&api.identity, &headers).await?,
        &invocation,
        &job,
    )
    .await
}

async fn cancel(
    State(api): State<Api>,
    headers: HeaderMap,
    Path((invocation, job)): Path<(String, String)>,
    RawQuery(query): RawQuery,
    body: Result<Json<Decision>, JsonRejection>,
) -> Result<Response, Error> {
    let mut guard = text_cancel_access(&api.identity, &headers).await?;
    let Json(decision) = body.map_err(|_| ArtifactError::Invalid)?;
    if query.is_some()
        || !result_id(&invocation)
        || !result_id(&job)
        || decision.consent != "cancel_personal_text_v1"
    {
        return Err(ArtifactError::Invalid.into());
    }
    if guard.view().user_id != decision.user_id
        || guard.view().personal_owner_id != decision.owner_id
    {
        return Err(ArtifactError::Forbidden.into());
    }
    let expected = Expected::from_headers(&headers)
        .map_err(|_| ArtifactError::Invalid)?
        .ok_or(ArtifactError::Invalid)?;
    let mut keys = headers.get_all("idempotency-key").iter();
    let key = keys
        .next()
        .and_then(|v| v.to_str().ok())
        .ok_or(ArtifactError::Invalid)?;
    let id = uuid::Uuid::parse_str(key).map_err(|_| ArtifactError::Invalid)?;
    if keys.next().is_some()
        || id.to_string() != key
        || id.get_version_num() != 4
        || id.get_variant() != uuid::Variant::RFC4122
    {
        return Err(ArtifactError::Invalid.into());
    }
    Store::cancel_personal_text(&mut guard, &invocation, &job, key, expected)
        .await
        .map_err(problem)?;
    inspect(guard, &invocation, &job).await
}
