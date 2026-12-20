//! Resolve immutable IDs from a personal approval. Never accept a user-supplied
//! object locator. No authority lock is held during storage I/O.
use super::*;
use crate::auth::routes::{text_result_access, text_stream_access};

#[derive(Clone, Copy)]
enum Purpose {
    ResultOnly,
    Stream,
}
use orange_protocol::personal_result::{MAX_BYTES, PersonalTextResult, result_id};

pub(super) fn routes() -> Router<Api> {
    Router::new()
        .route(
            "/api/v1/automation/text-result/orders/{invocation}/jobs/{job}",
            get(answer).layer(axum::Extension(Purpose::ResultOnly)),
        )
        .route(
            "/api/v1/automation/text-stream/orders/{invocation}/jobs/{job}/committed",
            get(answer).layer(axum::Extension(Purpose::Stream)),
        )
}

#[derive(PartialEq, Eq)]
struct Binding {
    artifact: ArtifactView,
    commit: String,
    response: String,
}

/// A separate result grant remains necessary even after successful execution.
/// A replacement invitation cannot restore access to a withdrawn friend's
/// results. A public delisting only affects new admissions.
pub(super) async fn check_source(tx: &mut Tx<'_>, job: &str) -> Result<(), ArtifactError> {
    let revoked: Option<bool> = sqlx::query_scalar(
        "SELECT i.revoked_at IS NOT NULL FROM jobs j JOIN personal_text_reviews r USING(quote_id)
         JOIN personal_invites i ON i.invite_id=r.friend_id
         WHERE j.job_id=$1 FOR SHARE OF i",
    )
    .bind(job)
    .fetch_optional(&mut **tx)
    .await?;
    if revoked == Some(true) {
        return Err(ArtifactError::NotFound);
    }
    Ok(())
}

async fn authorize(
    purpose: Purpose,
    api: &Api,
    headers: &HeaderMap,
    invocation: &str,
    job: &str,
) -> Result<(ArtifactActor, Binding), Error> {
    let mut guard = match purpose {
        Purpose::ResultOnly => text_result_access(&api.identity, headers).await?,
        Purpose::Stream => text_stream_access(&api.identity, headers).await?,
    };
    let actor = ArtifactActor::from_verified_session(guard.view(), false);
    let owner = guard.view().personal_owner_id.clone();
    let tx = guard.transaction();
    let (upload, artifact_id, version, commit, response): (String, String, String, String, String) =
        sqlx::query_as(
            "SELECT w.upload_id,c.artifact_id,c.version_id,c.commit_id,c.response_digest
         FROM jobs j JOIN personal_text_approvals p ON p.job_id=j.job_id AND p.quote_id=j.quote_id
         JOIN job_response_commits c ON c.job_id=j.job_id
         JOIN worker_output_uploads w ON w.job_id=c.job_id AND w.artifact_id=c.artifact_id
            AND w.response_digest=c.response_digest
         WHERE j.owner_id=$1 AND j.submitting_user_id=$2 AND j.invocation_id=$3
            AND j.job_id=$4 AND j.execution_state='succeeded' FOR SHARE OF j",
        )
        .bind(&owner)
        .bind(&actor.user)
        .bind(invocation)
        .bind(job)
        .fetch_optional(&mut **tx)
        .await
        .map_err(ArtifactError::Database)?
        .ok_or(ArtifactError::NotFound)?;
    check_source(tx, job).await?;
    let row = api.store.row_in(tx, &owner, &upload).await?;
    let artifact = view(&row)?;
    if artifact.artifact_id != artifact_id
        || artifact.version_id != version
        || artifact.media_type != outputs::MEDIA
        || artifact.owner_id != owner
        || artifact
            .size_bytes
            .parse::<usize>()
            .map_or(true, |n| n > MAX_BYTES)
    {
        return Err(ArtifactError::Integrity.into());
    }
    if artifact.state != "available" {
        return Err(ArtifactError::Deleted.into());
    }
    // Includes the input's current ACL, live version and retention policy.
    authority::resource(tx, &actor, &owner, &row, false, false).await?;
    guard.finish().await?;
    Ok((
        actor,
        Binding {
            artifact,
            commit,
            response,
        },
    ))
}

async fn answer(
    axum::Extension(purpose): axum::Extension<Purpose>,
    State(api): State<Api>,
    headers: HeaderMap,
    Path((invocation, job)): Path<(String, String)>,
    axum::extract::RawQuery(query): axum::extract::RawQuery,
    method: axum::http::Method,
) -> Result<Response, Error> {
    if method != axum::http::Method::GET
        || query.is_some()
        || !result_id(&invocation)
        || !result_id(&job)
    {
        return Err(ArtifactError::Invalid.into());
    }
    let _permit = api
        .downloads
        .clone()
        .try_acquire_owned()
        .map_err(|_| ArtifactError::Busy)?;
    let (actor, binding) = authorize(purpose, &api, &headers, &invocation, &job).await?;
    let v = &binding.artifact;
    let (actual, data, _) = api
        .store
        .read(&actor, &v.owner_id, &v.upload_id, &v.version_id)
        .await?;
    if actual != *v {
        return Err(ArtifactError::Integrity.into());
    }
    let output = PersonalTextResult::project(
        &actor.user,
        &v.owner_id,
        &invocation,
        &job,
        &binding.commit,
        &binding.response,
        &data.to_bytes(),
    )
    .ok_or(ArtifactError::Integrity)?;
    let response = private(Json(output).into_response());
    // Serialize before the final gate. Never deliver data on a stale grant.
    let (fresh, current) = authorize(purpose, &api, &headers, &invocation, &job).await?;
    if current != binding || actor.user != fresh.user || actor.session != fresh.session {
        return Err(ArtifactError::Forbidden.into());
    }
    Ok(response)
}
