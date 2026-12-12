//! Personal job metadata only. Reads neither refresh the source login nor grant access to artifacts.
use super::*;
use sqlx::{Postgres, Row, Transaction};
use uuid::Uuid;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Intent {
    verifier: String,
    scope: String,
    audience: String,
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Empty {}

pub(super) fn router() -> Router<Arc<UserIdentity>> {
    Router::new()
        .route(
            "/api/v1/account/job-recovery-grants/{grant}",
            axum::routing::put(register).delete(withdraw),
        )
        .route("/api/v1/automation/job-recovery", get(who))
        .route(
            "/api/v1/automation/job-recovery/owners/{owner}/jobs/{job}",
            get(status),
        )
}

pub(super) fn id(value: &str) -> bool {
    Uuid::parse_str(value).is_ok_and(|id| {
        id.get_version_num() == 4
            && id.get_variant() == uuid::Variant::RFC4122
            && id.to_string() == value
    })
}
async fn management(
    identity: &UserIdentity,
    headers: &HeaderMap,
    grant: &str,
) -> Result<users::UserSessionGuard, UserApiError> {
    if headers.contains_key(header::AUTHORIZATION)
        || !id(grant)
        || headers.get_all("idempotency-key").iter().count() != 1
        || headers.get("idempotency-key").and_then(|v| v.to_str().ok()) != Some(grant)
    {
        return Err(AuthError::Invalid.into());
    }
    let guard = identity.authenticate(headers).await?;
    check_write(
        headers,
        &identity.config.user_origin,
        &guard.view().csrf_token,
    )?;
    Ok(guard)
}

async fn register(
    State(identity): State<Arc<UserIdentity>>,
    Path(grant): Path<String>,
    headers: HeaderMap,
    body: Result<Json<Intent>, JsonRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let mut guard = management(&identity, &headers, &grant).await?;
    let Json(req) = body.map_err(|_| AuthError::Invalid)?;
    if req.scope != "jobs:read"
        || req.audience != "orange-personal-job-recovery-v1"
        || !orange_protocol::valid_digest(&req.verifier)
    {
        return Err(AuthError::Invalid.into());
    }
    let session = guard.view().session_id.clone();
    let user = guard.view().user_id.clone();
    let owner = guard.view().personal_owner_id.clone();
    let tx = guard.transaction();
    let inserted=sqlx::query("WITH instant AS (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint AS n)
        INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix)
        SELECT $1::text::uuid,$2,$3,$4,$5,n,n+600 FROM instant ON CONFLICT DO NOTHING")
        .bind(&grant).bind(&session).bind(&user).bind(&owner).bind(&req.verifier).execute(&mut **tx).await?;
    let expiry: Option<i64> = sqlx::query_scalar(
        "SELECT expires_unix FROM personal_job_grants WHERE grant_id=$1::text::uuid AND desktop_scope='jobs:read'
        AND session_id=$2 AND user_id=$3 AND owner_id=$4 AND verifier=$5 AND NOT revoked
        AND expires_unix>floor(extract(epoch FROM clock_timestamp())) FOR SHARE",
    )
    .bind(&grant)
    .bind(&session)
    .bind(&user)
    .bind(&owner)
    .bind(&req.verifier)
    .fetch_optional(&mut **tx)
    .await?;
    let expiry = expiry.ok_or(UserApiError(StatusCode::CONFLICT, "JOB_GRANT_CONFLICT"))?;
    if inserted.rows_affected() == 1 {
        crate::events::append(tx, &owner, &grant, "job_grant.registered", "jobs:read").await?;
    }
    guard.finish().await?;
    Ok(Json(
        serde_json::json!({"grant_id":grant,"user_id":user,"owner_id":owner,"expires_unix":expiry.to_string()}),
    ))
}

async fn withdraw(
    State(identity): State<Arc<UserIdentity>>,
    Path(grant): Path<String>,
    headers: HeaderMap,
) -> Result<StatusCode, UserApiError> {
    let mut guard = management(&identity, &headers, &grant).await?;
    let user = guard.view().user_id.clone();
    let owner = guard.view().personal_owner_id.clone();
    let session = guard.view().session_id.clone();
    let tx = guard.transaction();
    // A cancelled registration may still be in flight. Serialize it against
    // this tombstone so an older PUT can never restore a revoked grant.
    let n = sqlx::query("WITH instant AS (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint AS n)
        INSERT INTO personal_job_grants(grant_id,user_id,owner_id,session_id,created_unix,expires_unix,revoked)
        SELECT $1::text::uuid,$2,$3,$4,n,n+600,true FROM instant
        ON CONFLICT(grant_id) DO UPDATE SET revoked=true
        WHERE personal_job_grants.user_id=$2 AND personal_job_grants.owner_id=$3 AND personal_job_grants.desktop_scope='jobs:read' AND NOT personal_job_grants.revoked")
        .bind(&grant).bind(user).bind(&owner).bind(session).execute(&mut **tx).await?;
    if n.rows_affected() == 1 {
        crate::events::append(tx, &owner, &grant, "job_grant.withdrawn", "jobs:read").await?;
    }
    guard.finish().await?;
    Ok(StatusCode::NO_CONTENT)
}

struct Read {
    tx: Transaction<'static, Postgres>,
    user: String,
    owner: String,
    expires: i64,
}
impl Read {
    async fn open(identity: &UserIdentity, headers: &HeaderMap) -> Result<Self, UserApiError> {
        let mut values = headers.get_all(header::AUTHORIZATION).iter();
        let value = values
            .next()
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .ok_or(AuthError::Unauthenticated)?;
        let (grant, secret) = value
            .strip_prefix("oj1.")
            .and_then(|v| v.split_once('.'))
            .ok_or(AuthError::Unauthenticated)?;
        if headers.contains_key(header::COOKIE)
            || values.next().is_some()
            || !id(grant)
            || !orange_protocol::valid_digest(secret)
        {
            return Err(AuthError::Unauthenticated.into());
        }
        let mut tx = identity.pool.begin().await?;
        let row=sqlx::query("SELECT g.user_id,g.owner_id,least(g.expires_unix,s.idle_expires_at,s.absolute_expires_at) AS expires
           FROM user_sessions s JOIN users u ON u.user_id=s.user_id JOIN owners o ON o.owner_id=u.personal_owner_id
           JOIN personal_job_grants g ON g.session_id=s.session_id AND g.owner_id=o.owner_id AND g.user_id=u.user_id
           WHERE g.grant_id=$1::text::uuid AND g.desktop_scope='jobs:read' AND g.verifier=$2 AND NOT g.revoked AND NOT s.revoked AND u.active AND o.state='active'
           FOR SHARE OF s,u,o,g").bind(grant).bind(hash_secret(value)).fetch_optional(&mut *tx).await?.ok_or(AuthError::Unauthenticated)?;
        let expires = row.try_get("expires")?;
        if database_time(&mut tx).await? >= expires {
            return Err(AuthError::Unauthenticated.into());
        }
        Ok(Self {
            user: row.try_get("user_id")?,
            owner: row.try_get("owner_id")?,
            expires,
            tx,
        })
    }
    async fn finish(mut self) -> Result<(), UserApiError> {
        if database_time(&mut self.tx).await? >= self.expires {
            return Err(AuthError::Unauthenticated.into());
        }
        self.tx.commit().await?;
        Ok(())
    }
}

async fn who(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<Empty>, QueryRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    query.map_err(|_| AuthError::Invalid)?;
    let read = Read::open(&identity, &headers).await?;
    let response =
        serde_json::json!({"owner_id":read.owner,"user_id":read.user,"scope":"jobs:read"});
    read.finish().await?;
    Ok(Json(response))
}
async fn status(
    State(identity): State<Arc<UserIdentity>>,
    Path((owner, job)): Path<(String, String)>,
    headers: HeaderMap,
    query: Result<Query<Empty>, QueryRejection>,
) -> Result<Response, UserApiError> {
    query.map_err(|_| AuthError::Invalid)?;
    let mut read = Read::open(&identity, &headers).await?;
    if read.owner != owner {
        return Err(AuthError::Forbidden.into());
    }
    if !valid_id(&job) || matches!(job.as_str(), "." | "..") {
        return Err(AuthError::Invalid.into());
    }
    let row=sqlx::query("SELECT job_id,root_budget_id,invocation_id,execution_state,settlement_state,reserved,charge,state_revision
        FROM jobs WHERE owner_id=$1 AND submitting_user_id=$2 AND job_id=$3 FOR SHARE")
        .bind(&owner).bind(&read.user).bind(&job).fetch_optional(&mut *read.tx).await?;
    read.finish().await?;
    let row = row.ok_or(UserApiError(StatusCode::NOT_FOUND, "NOT_FOUND"))?;
    let result = crate::job_revision::Status {
        view: crate::store::job_view(&row).map_err(|_| AuthError::Unavailable)?,
        revision: row.try_get("state_revision")?,
    };
    Ok(result.into_response())
}
