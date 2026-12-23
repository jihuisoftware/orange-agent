//! Personal provider-only statement. No buyer, Job, device, case or payment identifiers.
use super::*;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Filter {
    category: Option<String>,
    after: Option<String>,
}

#[derive(Serialize)]
struct Entry {
    reference: String,
    category: String,
    modality: String,
    state: String,
    recorded_unix: String,
    units: Option<String>,
    eligible_unix: Option<String>,
    released_unix: Option<String>,
}

pub(super) async fn list(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<Filter>, QueryRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let mut access = Access::scoped(&identity, &headers, DesktopScope::Statement, false).await?;
    let Query(filter) = query.map_err(|_| AuthError::Invalid)?;
    let category = filter.category.as_deref().unwrap_or("all");
    if !matches!(category, "all" | "delivered" | "unsuccessful")
        || filter.after.as_deref().is_some_and(|v| !job_grants::id(v))
    {
        return Err(AuthError::Invalid.into());
    }
    // One PostgreSQL snapshot across the balance and page. Read posted wallet
    // buckets directly; historical releases may have since been spent or held.
    let rows = sqlx::query(include_str!("statement.sql"))
        .bind(&access.owner)
        .bind(&access.user)
        .bind(category)
        .bind(filter.after.as_deref())
        .fetch_all(&mut *access.tx)
        .await?;
    let summary = rows.first().ok_or(AuthError::Unavailable)?;
    if !summary.try_get::<bool, _>("valid_cursor")? {
        return Err(AuthError::Invalid.into());
    }
    let mut data = Vec::new();
    for r in rows.iter().take(16) {
        let Some(reference) = r.try_get::<Option<String>, _>("reference")? else {
            continue;
        };
        let state: String = r.try_get("state")?;
        let units = match state.as_str() {
            "pending" | "review" | "on_hold" | "available" => {
                Some(r.try_get::<i64, _>("units")?.to_string())
            }
            "failed" | "cancelled" | "zero" => Some("0".to_owned()),
            _ => None,
        };
        let eligible_unix = if matches!(
            state.as_str(),
            "pending" | "review" | "on_hold" | "available"
        ) {
            Some(r.try_get::<i64, _>("eligible")?.to_string())
        } else {
            None
        };
        let released_unix = if state == "available" {
            Some(r.try_get::<i64, _>("released")?.to_string())
        } else {
            None
        };
        data.push(Entry {
            reference,
            category: r.try_get("category")?,
            modality: r.try_get("modality")?,
            recorded_unix: r.try_get::<i64, _>("recorded")?.to_string(),
            state,
            units,
            eligible_unix,
            released_unix,
        });
    }
    let cursor = if rows.len() > 16 {
        data.last().map(|entry| entry.reference.clone())
    } else {
        None
    };
    let result = serde_json::json!({"user_id":access.user,"owner_id":access.owner,
        "scope":access.scope.name(),"category":category,"withdrawable":false,
        "available":summary.try_get::<String,_>("available")?,
        "pending":summary.try_get::<String,_>("pending")?,
        "reserved":summary.try_get::<String,_>("reserved")?,
        "data":data,"next_cursor":cursor});
    access.finish().await?;
    Ok(Json(result))
}
