//! Explicitly stop one original budget. The session owns the request and the service owns recovery.
use super::*;
use crate::auth::users::UserSessionGuard;
use orange_protocol::{team::TeamRole, valid_id};
use serde::Serialize;
use serde_json::{Value, json};
use sqlx::Row;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Close {
    reason: Reason,
}
#[derive(Deserialize, Serialize)]
#[serde(rename_all = "snake_case")]
enum Reason {
    Cancelled,
}

async fn authorize(
    g: &mut UserSessionGuard,
    owner: &str,
    root: &str,
    write: bool,
) -> Result<(), UserApiError> {
    if !valid_id(root) || !valid_id(owner) {
        return Err(TeamError::Invalid.into());
    }
    if g.view().personal_owner_id != owner {
        let user = g.view().user_id.clone();
        crate::team::organization_row(g.transaction(), owner, false).await?;
        let role = crate::team::membership(g.transaction(), owner, &user).await?;
        if !matches!(role, TeamRole::Owner | TeamRole::Admin)
            && (write || role != TeamRole::Billing)
        {
            return Err(TeamError::Forbidden.into());
        }
    }
    Ok(())
}

pub(super) async fn status(
    State(i): State<Arc<UserIdentity>>,
    Path((owner, root)): Path<(String, String)>,
    h: HeaderMap,
    q: axum::extract::RawQuery,
) -> Result<Json<Value>, UserApiError> {
    let mut g = i.authenticate(&h).await?;
    authorize(&mut g, &owner, &root, false).await?;
    if q.0.is_some() {
        return Err(TeamError::Invalid.into());
    }
    let view = scoped_status(g.transaction(), &owner, &root).await?;
    g.finish().await?;
    Ok(Json(view))
}

pub(super) async fn scoped_status(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    owner: &str,
    root: &str,
) -> Result<Value, UserApiError> {
    let view:Value=sqlx::query_scalar("SELECT jsonb_build_object('owner_id',b.owner_id,'root_budget_id',b.root_budget_id,'state',b.state,
        'spent',b.spent::text,'reserved',b.reserved::text,'open_jobs',(SELECT count(*)::text FROM jobs j WHERE j.root_budget_id=b.root_budget_id AND job_admission_open(j.execution_state,j.settlement_state)),
        'closure_id',c.closure_id,'reason',c.reason) FROM budget_roots b LEFT JOIN budget_root_closures c USING(root_budget_id,owner_id)
        WHERE b.owner_id=$1 AND b.root_budget_id=$2")
        .bind(owner).bind(root).fetch_optional(&mut **tx).await?.ok_or(UserApiError(StatusCode::NOT_FOUND,"NOT_FOUND"))?;
    Ok(view)
}

pub(super) async fn close(
    State(i): State<Arc<UserIdentity>>,
    Path((owner, root)): Path<(String, String)>,
    h: HeaderMap,
    q: axum::extract::RawQuery,
    body: Result<Json<Close>, JsonRejection>,
) -> Result<Json<Value>, UserApiError> {
    let (mut g, key) = team_management::write(&i, &h, None).await?;
    authorize(&mut g, &owner, &root, true).await?;
    if q.0.is_some() {
        return Err(TeamError::Invalid.into());
    }
    let Json(req) = body.map_err(|_| TeamError::Invalid)?;
    let actor = g.view().user_id.clone();
    let digest = orange_protocol::request_digest("budget.cancel.v1", &(&owner, &root, &req))
        .map_err(|_| TeamError::Invalid)?;
    let tx = g.transaction();
    let state: String = sqlx::query_scalar(
        "SELECT state FROM budget_roots WHERE owner_id=$1 AND root_budget_id=$2 FOR UPDATE",
    )
    .bind(&owner)
    .bind(&root)
    .fetch_optional(&mut **tx)
    .await?
    .ok_or(UserApiError(StatusCode::NOT_FOUND, "NOT_FOUND"))?;
    let accepted = if state == "active" {
        sqlx::query("INSERT INTO budget_root_closures(root_budget_id,owner_id,closure_id,requested_by,request_key,request_digest,reason)
            VALUES($1,$2,$3,$4,$5,$6,'cancelled') ON CONFLICT DO NOTHING")
            .bind(&root).bind(&owner).bind(uuid::Uuid::new_v4().to_string()).bind(&actor).bind(&key).bind(&digest).execute(&mut **tx).await?.rows_affected()==1
    } else {
        false
    };
    let row=sqlx::query("SELECT closure_id,requested_by,request_key,request_digest,reason FROM budget_root_closures WHERE root_budget_id=$1 AND owner_id=$2")
        .bind(&root).bind(&owner).fetch_optional(&mut **tx).await?.ok_or(UserApiError(StatusCode::CONFLICT,"BUDGET_CLOSURE_CONFLICT"))?;
    if row.try_get::<String, _>("requested_by")? != actor
        || row.try_get::<String, _>("request_key")? != key
        || row.try_get::<String, _>("request_digest")? != digest
    {
        return Err(UserApiError(
            StatusCode::CONFLICT,
            "BUDGET_CLOSURE_CONFLICT",
        ));
    }
    if accepted {
        sqlx::query(
            "UPDATE budget_roots SET state='closing' WHERE root_budget_id=$1 AND owner_id=$2",
        )
        .bind(&root)
        .bind(&owner)
        .execute(&mut **tx)
        .await?;
        sqlx::query("INSERT INTO budget_closure_job_stops(job_id,root_budget_id) SELECT job_id,root_budget_id FROM jobs
            WHERE root_budget_id=$1 AND owner_id=$2 AND execution_state IN ('queued','running') AND settlement_state='pending'")
            .bind(&root).bind(&owner).execute(&mut **tx).await?;
        sqlx::query("SELECT finish_budget_root_closure($1)")
            .bind(&root)
            .execute(&mut **tx)
            .await?;
        crate::events::append(tx, &owner, &root, "budget.closure_requested", &digest)
            .await
            .map_err(|_| AuthError::Unavailable)?;
    }
    let receipt = json!({"owner_id":owner,"root_budget_id":root,"closure_id":row.try_get::<String,_>("closure_id")?,"reason":row.try_get::<String,_>("reason")?});
    g.finish().await?;
    Ok(Json(receipt))
}
