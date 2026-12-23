use super::schedule_drafts::{draft_id, missing, scope};
use super::*;
use orange_protocol::schedule_drafts::{DraftVersion, VersionPage};
use sqlx::Row;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Page {
    cursor: Option<String>,
    limit: Option<u8>,
}

fn cursor(
    owner: &str,
    user: &str,
    schedule: &str,
    anchor: i64,
    before: i64,
) -> Result<String, UserApiError> {
    let digest = orange_protocol::request_digest(
        "schedule.draft-version-cursor.v1",
        &(
            owner,
            user,
            schedule,
            anchor.to_string(),
            before.to_string(),
        ),
    )
    .map_err(|_| AuthError::Unavailable)?;
    Ok(format!("1.{anchor}.{before}.{digest}"))
}
fn bounds(
    raw: &str,
    owner: &str,
    user: &str,
    schedule: &str,
    first: i64,
    head: i64,
) -> Result<(i64, i64), UserApiError> {
    if raw.len() > 112 {
        return Err(AuthError::Invalid.into());
    }
    let mut parts = raw.split('.');
    let (Some("1"), Some(a), Some(b), Some(_), None) = (
        parts.next(),
        parts.next(),
        parts.next(),
        parts.next(),
        parts.next(),
    ) else {
        return Err(AuthError::Invalid.into());
    };
    let anchor = a.parse::<i64>().map_err(|_| AuthError::Invalid)?;
    let before = b.parse::<i64>().map_err(|_| AuthError::Invalid)?;
    if first >= before
        || before > anchor
        || anchor > head
        || cursor(owner, user, schedule, anchor, before)? != raw
    {
        return Err(AuthError::Invalid.into());
    }
    Ok((anchor, before - 1))
}

pub(super) async fn list(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path((owner, id)): Path<(String, String)>,
    query: Result<Query<Page>, QueryRejection>,
) -> Result<Json<VersionPage>, UserApiError> {
    let (mut g, _) = scope(&identity, &headers, &owner, false).await?;
    let id = draft_id(&id)?;
    let user = g.view().user_id.clone();
    let Query(q) = query.map_err(|_| AuthError::Invalid)?;
    let limit = q.limit.unwrap_or(10);
    if !(1..=16).contains(&limit) {
        return Err(AuthError::Invalid.into());
    }
    let tx = g.transaction();
    let span:Option<(i64,Option<i64>)>=sqlx::query_as("SELECT d.revision,(SELECT min(v.revision) FROM agent_schedule_draft_versions v WHERE v.owner_id=d.owner_id AND v.schedule_id=d.schedule_id AND v.creator_id=d.creator_id)
         FROM agent_schedule_drafts d WHERE d.owner_id=$1 AND d.creator_id=$2 AND d.schedule_id=$3::text::uuid").bind(&owner).bind(&user).bind(id).fetch_optional(&mut **tx).await?;
    let (head, first) = span.ok_or_else(missing)?;
    let first = first.ok_or(AuthError::Unavailable)?;
    if first <= 0 || first > head {
        return Err(AuthError::Unavailable.into());
    }
    let (anchor, upper) = match q.cursor {
        Some(c) => bounds(&c, &owner, &user, id, first, head)?,
        None => (head, head),
    };
    let rows=sqlx::query("SELECT revision,state,capture,floor(extract(epoch FROM changed_at))::bigint AS changed,review FROM agent_schedule_draft_versions
        WHERE owner_id=$1 AND creator_id=$2 AND schedule_id=$3::text::uuid AND revision<=$4 ORDER BY revision DESC LIMIT $5")
        .bind(&owner).bind(&user).bind(id).bind(upper).bind(i64::from(limit)).fetch_all(&mut **tx).await?;
    let wanted = (upper - first + 1).min(i64::from(limit));
    if rows.len() != usize::try_from(wanted).map_err(|_| AuthError::Unavailable)? {
        return Err(AuthError::Unavailable.into());
    }
    let mut versions = Vec::with_capacity(rows.len());
    for (offset, row) in rows.into_iter().enumerate() {
        let revision: i64 = row.try_get("revision")?;
        if revision != upper - i64::try_from(offset).map_err(|_| AuthError::Unavailable)? {
            return Err(AuthError::Unavailable.into());
        }
        let raw: serde_json::Value = row.try_get("review")?;
        versions.push(DraftVersion {
            revision: revision.to_string(),
            state: row.try_get("state")?,
            capture: row.try_get("capture")?,
            changed_unix: row.try_get::<i64, _>("changed")?.to_string(),
            review: serde_json::from_value(raw).map_err(|_| AuthError::Unavailable)?,
        });
    }
    let last = upper - wanted + 1;
    let next_cursor = if last > first {
        Some(cursor(&owner, &user, id, anchor, last)?)
    } else {
        None
    };
    g.finish().await?;
    Ok(Json(VersionPage {
        owner_id: owner,
        creator_id: user,
        schedule_id: id.into(),
        anchor_revision: anchor.to_string(),
        first_retained_revision: first.to_string(),
        earlier_versions_unavailable: first > 1,
        versions,
        next_cursor,
    }))
}
