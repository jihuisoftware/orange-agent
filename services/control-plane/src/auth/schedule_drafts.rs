use super::*;
use crate::auth::users::UserSessionGuard;
use orange_protocol::schedule_drafts::{
    CancelDraft, DraftForecast, DraftPage, DraftReceipt, DraftView, ExecutorRef,
    ForecastOccurrence, SaveDraft, ScheduleSpec,
};
use serde_json::{Value, json};
use sqlx::{Row, postgres::PgRow};
use uuid::Uuid;

fn invalid() -> UserApiError {
    AuthError::Invalid.into()
}
fn conflict() -> UserApiError {
    UserApiError(StatusCode::CONFLICT, "SCHEDULE_REVISION_CONFLICT")
}
pub(super) fn missing() -> UserApiError {
    UserApiError(StatusCode::NOT_FOUND, "NOT_FOUND")
}
pub(super) fn draft_id(value: &str) -> Result<&str, UserApiError> {
    let parsed = Uuid::parse_str(value).map_err(|_| invalid())?;
    if parsed.get_version_num() != 4
        || parsed.get_variant() != uuid::Variant::RFC4122
        || parsed.to_string() != value
    {
        return Err(invalid());
    }
    Ok(value)
}
fn revision(raw: &str) -> Result<i64, UserApiError> {
    raw.parse::<i64>()
        .ok()
        .filter(|v| *v >= 0 && v.to_string() == raw)
        .ok_or_else(invalid)
}
pub(super) async fn scope(
    identity: &UserIdentity,
    headers: &HeaderMap,
    owner: &str,
    write: bool,
) -> Result<(UserSessionGuard, bool), UserApiError> {
    if !valid_id(owner) {
        return Err(invalid());
    }
    let mut g = identity.authenticate(headers).await?;
    if write {
        check_write(headers, &identity.config.user_origin, &g.view().csrf_token)?;
    }
    let user = g.view().user_id.clone();
    let role = crate::artifacts::authority::user_scope(g.transaction(), &user, owner, write)
        .await
        .map_err(|e| match e {
            crate::artifacts::ArtifactError::Database(e) => UserApiError::from(e),
            _ => AuthError::Forbidden.into(),
        })?;
    Ok((g, role.is_none_or(|r| r.can_create_content())))
}
fn projected(row: &PgRow) -> Result<DraftView, UserApiError> {
    Ok(DraftView {
        owner_id: row.try_get("owner_id")?,
        creator_id: row.try_get("creator_id")?,
        schedule_id: row.try_get("id")?,
        state: row.try_get("state")?,
        revision: row.try_get::<i64, _>("revision")?.to_string(),
        organization_policy: row
            .try_get::<Option<i64>, _>("organization_policy")?
            .map(|v| v.to_string()),
        spec: serde_json::from_value(row.try_get("spec")?).map_err(|_| AuthError::Unavailable)?,
    })
}
pub(super) async fn templates(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
) -> Result<Json<Value>, UserApiError> {
    let g = identity.authenticate(&headers).await?;
    let mut data = Vec::new();
    for t in orange_agent_runtime::skills::bundled().map_err(|_| AuthError::Unavailable)? {
        data.push(json!({"pin":t.pin().map_err(|_|AuthError::Unavailable)?,"name":t.name,"scenario":t.scenario}));
    }
    g.finish().await?;
    Ok(Json(json!({"templates":data})))
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Page {
    after: Option<String>,
    limit: Option<u16>,
}
pub(super) async fn list(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path(owner): Path<String>,
    query: Result<Query<Page>, QueryRejection>,
) -> Result<Json<DraftPage>, UserApiError> {
    let (mut g, can_manage) = scope(&identity, &headers, &owner, false).await?;
    let query = query.map_err(|_| invalid())?.0;
    let after = query.after.as_deref().map(draft_id).transpose()?;
    let limit = query.limit.unwrap_or(25);
    if !(1..=50).contains(&limit) {
        return Err(invalid());
    }
    let user = g.view().user_id.clone();
    let mut rows=sqlx::query("SELECT *,schedule_id::text AS id FROM agent_schedule_drafts WHERE owner_id=$1 AND creator_id=$2 AND ($3::text IS NULL OR schedule_id>$3::text::uuid)
        ORDER BY schedule_id LIMIT $4").bind(&owner).bind(user).bind(after).bind(i64::from(limit)+1).fetch_all(&mut **g.transaction()).await?;
    let more = rows.len() > usize::from(limit);
    rows.truncate(usize::from(limit));
    let drafts = rows.iter().map(projected).collect::<Result<Vec<_>, _>>()?;
    let next_cursor = drafts
        .last()
        .filter(|_| more)
        .map(|d| d.schedule_id.clone());
    g.finish().await?;
    Ok(Json(DraftPage {
        can_manage,
        drafts,
        next_cursor,
    }))
}
pub(super) async fn get_one(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path((owner, schedule)): Path<(String, String)>,
) -> Result<Json<DraftView>, UserApiError> {
    let (mut g, _) = scope(&identity, &headers, &owner, false).await?;
    let view = owned_draft(&mut g, &owner, &schedule).await?;
    g.finish().await?;
    Ok(Json(view))
}

async fn owned_draft(
    g: &mut UserSessionGuard,
    owner: &str,
    schedule: &str,
) -> Result<DraftView, UserApiError> {
    let user = g.view().user_id.clone();
    let row = sqlx::query(
        "SELECT *,schedule_id::text AS id FROM agent_schedule_drafts
        WHERE owner_id=$1 AND creator_id=$2 AND schedule_id=$3::text::uuid",
    )
    .bind(owner)
    .bind(user)
    .bind(draft_id(schedule)?)
    .fetch_optional(&mut **g.transaction())
    .await?
    .ok_or_else(missing)?;
    projected(&row)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ForecastQuery {
    revision: String,
    as_of_utc: String,
    limit: Option<u8>,
}
pub(super) async fn forecast(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path((owner, schedule)): Path<(String, String)>,
    query: Result<Query<ForecastQuery>, QueryRejection>,
) -> Result<Json<DraftForecast>, UserApiError> {
    use orange_protocol::schedule_calendar::{PreviewCalendar, PreviewEffect};
    let (mut guard, _) = scope(&identity, &headers, &owner, false).await?;
    let view = owned_draft(&mut guard, &owner, &schedule).await?;
    let Query(params) = query.map_err(|_| invalid())?;
    revision(&params.revision)?;
    if view.state != "draft" {
        return Err(UserApiError(StatusCode::GONE, "SCHEDULE_DRAFT_CANCELLED"));
    }
    if view.revision != params.revision {
        return Err(conflict());
    }
    let request = PreviewCalendar {
        rule: view.spec.calendar,
        as_of_utc: params.as_of_utc,
        processed_through_utc: None,
        effect: PreviewEffect::ReadOnly,
        limit: params.limit.unwrap_or(5),
    };
    let result = crate::schedule_calendar::preview(&request).map_err(|_| invalid())?;
    let mut upcoming = Vec::with_capacity(result.upcoming.len());
    for slot in result.upcoming {
        let occurrence_id =
            crate::schedule_calendar::occurrence_id(&owner, &schedule, &slot.scheduled_utc)
                .map_err(|_| AuthError::Unavailable)?;
        upcoming.push(ForecastOccurrence {
            occurrence_id,
            slot,
        });
    }
    let response = DraftForecast {
        owner_id: owner,
        creator_id: view.creator_id,
        schedule_id: schedule,
        revision: view.revision,
        as_of_utc: request.as_of_utc,
        time_zone: result.time_zone,
        tzdb_version: result.tzdb_version,
        upcoming,
    };
    guard.finish().await?;
    Ok(Json(response))
}
pub(super) async fn save(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path((owner, schedule)): Path<(String, String)>,
    body: Result<Json<SaveDraft>, JsonRejection>,
) -> Result<Json<DraftReceipt>, UserApiError> {
    let (g, _) = scope(&identity, &headers, &owner, true).await?;
    let Json(mut change) = body.map_err(|_| invalid())?;
    change.spec.calendar.weekdays.sort_unstable();
    change.spec.requested_resources.sort();
    mutate(
        g,
        &headers,
        &owner,
        &schedule,
        &change.expected_revision,
        Some(change.spec),
    )
    .await
}
pub(super) async fn cancel(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path((owner, schedule)): Path<(String, String)>,
    body: Result<Json<CancelDraft>, JsonRejection>,
) -> Result<Json<DraftReceipt>, UserApiError> {
    let (g, _) = scope(&identity, &headers, &owner, true).await?;
    let Json(change) = body.map_err(|_| invalid())?;
    mutate(
        g,
        &headers,
        &owner,
        &schedule,
        &change.expected_revision,
        None,
    )
    .await
}
async fn validate(
    g: &mut UserSessionGuard,
    owner: &str,
    spec: &ScheduleSpec,
) -> Result<(), UserApiError> {
    crate::schedule_calendar::validate_rule(&spec.calendar).map_err(|_| invalid())?;
    let host = match &spec.executor {
        ExecutorRef::LocalHost { id } | ExecutorRef::ManagedHost { id } => id,
    };
    if !valid_id(host)
        || spec.requested_resources.len() > 16
        || spec.requested_resources.iter().any(|r| !valid_id(r))
        || spec.requested_resources.windows(2).any(|p| p[0] == p[1])
        || !(1..=60).contains(&spec.run_minutes)
        || spec.daily_limit.0.units() < spec.per_run_limit.0.units()
        || (spec.daily_limit.0.units() > 0 && spec.budget_root_id.is_none())
    {
        return Err(invalid());
    }
    let templates = orange_agent_runtime::skills::bundled().map_err(|_| AuthError::Unavailable)?;
    let template = templates
        .iter()
        .find(|t| t.id == spec.template.id && t.version == spec.template.version)
        .ok_or_else(invalid)?;
    if template.pin().map_err(|_| AuthError::Unavailable)?.digest != spec.template.digest {
        return Err(invalid());
    }
    if let Some(root) = &spec.budget_root_id {
        if !valid_id(root) {
            return Err(invalid());
        }
        let user = g.view().user_id.clone();
        let limit:Option<i64>=sqlx::query_scalar("SELECT limit_amount FROM budget_roots WHERE root_budget_id=$1 AND owner_id=$2 AND state='active' FOR SHARE")
            .bind(root).bind(owner).fetch_optional(&mut **g.transaction()).await?;
        let limit = limit.ok_or(AuthError::Forbidden)?;
        crate::store::check_budget_actor(g.transaction(), &user, owner, root)
            .await
            .map_err(|e| match e {
                crate::store::StoreError::Database(e) => UserApiError::from(e),
                _ => AuthError::Forbidden.into(),
            })?;
        if spec.per_run_limit.0.units() > limit {
            return Err(invalid());
        }
    }
    Ok(())
}
async fn mutate(
    mut g: UserSessionGuard,
    headers: &HeaderMap,
    owner: &str,
    schedule: &str,
    expected: &str,
    spec: Option<ScheduleSpec>,
) -> Result<Json<DraftReceipt>, UserApiError> {
    let id = draft_id(schedule)?;
    let version = revision(expected)?;
    let user = g.view().user_id.clone();
    let key = headers["idempotency-key"].to_str().map_err(|_| invalid())?;
    let digest =
        orange_protocol::request_digest("agent.schedule.draft.v1", &(owner, id, expected, &spec))
            .map_err(|_| invalid())?;
    // Namespace and typed tuple avoid ambiguity when user-provided identifiers contain punctuation.
    for lock in [
        json!(["draft-request", owner, user, key]),
        json!(["draft", owner, id]),
    ] {
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))")
            .bind(lock.to_string())
            .execute(&mut **g.transaction())
            .await?;
    }
    let prior=sqlx::query("SELECT digest,schedule_id::text AS id,applied_revision,applied_state FROM agent_schedule_draft_receipts
        WHERE owner_id=$1 AND user_id=$2 AND request_key=$3").bind(owner).bind(&user).bind(key).fetch_optional(&mut **g.transaction()).await?;
    if let Some(p) = prior {
        if p.try_get::<String, _>("digest")? != digest {
            return Err(UserApiError(StatusCode::CONFLICT, "IDEMPOTENCY_CONFLICT"));
        }
        let result = DraftReceipt {
            schedule_id: p.try_get("id")?,
            applied_revision: p.try_get::<i64, _>("applied_revision")?.to_string(),
            applied_state: p.try_get("applied_state")?,
        };
        g.finish().await?;
        return Ok(Json(result));
    }
    let current:Option<(String,i64,String)>=sqlx::query_as("SELECT creator_id,revision,state FROM agent_schedule_drafts WHERE owner_id=$1 AND schedule_id=$2::text::uuid FOR UPDATE")
        .bind(owner).bind(id).fetch_optional(&mut **g.transaction()).await?;
    if let Some((creator, rev, state)) = &current {
        if creator != &user {
            return Err(missing());
        }
        if rev != &version || state != "draft" {
            return Err(conflict());
        }
    } else if version != 0 || spec.is_none() {
        return Err(missing());
    }
    let next = version.checked_add(1).ok_or_else(invalid)?;
    let state = if let Some(spec) = spec {
        validate(&mut g, owner, &spec).await?;
        let policy: Option<i64> = sqlx::query_scalar(
            "SELECT policy_version FROM organizations WHERE organization_id=$1 FOR SHARE",
        )
        .bind(owner)
        .fetch_optional(&mut **g.transaction())
        .await?;
        let json = serde_json::to_value(spec).map_err(|_| invalid())?;
        sqlx::query("INSERT INTO agent_schedule_drafts(owner_id,schedule_id,creator_id,revision,state,spec,organization_policy)
            VALUES($1,$2::text::uuid,$3,$4,'draft',$5,$6) ON CONFLICT(owner_id,schedule_id) DO UPDATE SET revision=excluded.revision,
            spec=excluded.spec,organization_policy=excluded.organization_policy,updated_at=clock_timestamp()")
            .bind(owner).bind(id).bind(&user).bind(next).bind(json).bind(policy).execute(&mut **g.transaction()).await?;
        "draft"
    } else {
        sqlx::query("UPDATE agent_schedule_drafts SET revision=$3,state='cancelled',updated_at=clock_timestamp() WHERE owner_id=$1 AND schedule_id=$2::text::uuid")
            .bind(owner).bind(id).bind(next).execute(&mut **g.transaction()).await?;
        "cancelled"
    };
    sqlx::query("INSERT INTO agent_schedule_draft_receipts(owner_id,user_id,request_key,digest,schedule_id,applied_revision,applied_state)
        VALUES($1,$2,$3,$4,$5::text::uuid,$6,$7)").bind(owner).bind(user).bind(key).bind(digest).bind(id).bind(next).bind(state)
        .execute(&mut **g.transaction()).await?;
    g.finish().await?;
    Ok(Json(DraftReceipt {
        schedule_id: id.into(),
        applied_revision: next.to_string(),
        applied_state: state.into(),
    }))
}
