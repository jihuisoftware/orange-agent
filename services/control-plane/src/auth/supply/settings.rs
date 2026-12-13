//! Independent personal window and minimum net rate authority. Never grants
//! a resume or an interruption, and never rewrites a frozen price.
use super::*;
use orange_protocol::provider_rates::MinimumNetRates;
use sqlx::postgres::PgRow;

#[derive(Serialize)]
pub(super) struct Settings {
    local_state: String,
    window_open: bool,
    zone: String,
    days: i32,
    start_minute: i32,
    end_minute: i32,
    revision: String,
}
impl Settings {
    pub(super) fn read(row: &PgRow) -> Result<Self, UserApiError> {
        Ok(Self {
            local_state: row.try_get("local_state")?,
            window_open: row.try_get("window_open")?,
            zone: row.try_get("zone")?,
            days: row.try_get("days")?,
            start_minute: row.try_get("start_minute")?,
            end_minute: row.try_get("end_minute")?,
            revision: row.try_get::<i64, _>("window_revision")?.to_string(),
        })
    }
    pub(super) fn allows(&self) -> bool {
        self.window_open
            && matches!(
                self.local_state.as_str(),
                "legacy" | "ready_auto" | "ready_manual" | "ready_continuous"
            )
    }
}

#[derive(Deserialize, Serialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub(super) enum Setting {
    Window {
        node_version: String,
        expected_revision: String,
        zone: String,
        days: i32,
        start_minute: i32,
        end_minute: i32,
    },
    Rate {
        node_version: String,
        expected_revision: String,
        price_version: String,
        profile: String,
        minimum: MinimumNetRates,
    },
}

fn conflict() -> UserApiError {
    UserApiError(StatusCode::CONFLICT, "SUPPLY_SETTINGS_CHANGED")
}

async fn authorize(
    identity: &UserIdentity,
    headers: &HeaderMap,
    node: &str,
) -> Result<Access, UserApiError> {
    let access = Access::open(identity, headers, false).await?;
    if access.scope != DesktopScope::Settings {
        return Err(AuthError::Forbidden.into());
    }
    if !identifier(node) {
        return Err(AuthError::Invalid.into());
    }
    Ok(access)
}

pub(super) async fn write(
    State(identity): State<Arc<UserIdentity>>,
    Path(node): Path<String>,
    headers: HeaderMap,
    body: Result<Json<Setting>, JsonRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let mut access = authorize(&identity, &headers, &node).await?;
    let Json(input) = body.map_err(|_| AuthError::Invalid)?;
    let request = super::super::super::single_write_header(&headers, "idempotency-key")
        .filter(|k| job_grants::id(k))
        .ok_or(AuthError::Invalid)?;
    let (kind, epoch, expected) = match &input {
        Setting::Window {
            node_version,
            expected_revision,
            ..
        } => (
            "window",
            version(node_version)?,
            version(expected_revision)?,
        ),
        Setting::Rate {
            node_version,
            expected_revision,
            ..
        } => ("rate", version(node_version)?, version(expected_revision)?),
    };
    let next = expected.checked_add(1).ok_or(AuthError::Invalid)?;
    if epoch == 0 {
        return Err(AuthError::Invalid.into());
    }
    let digest = orange_protocol::request_digest(
        "personal.supply.settings.v1",
        &(
            &access.user,
            &access.owner,
            &access.environment,
            &node,
            &input,
        ),
    )
    .map_err(|_| AuthError::Invalid)?;
    let (current, state): (i64, String) = sqlx::query_as(
        "SELECT version,state FROM nodes
        WHERE node_id=$1 AND owner_id=$2 AND environment=$3 FOR UPDATE",
    )
    .bind(&node)
    .bind(&access.owner)
    .bind(&access.environment)
    .fetch_optional(&mut *access.tx)
    .await?
    .ok_or(UserApiError(StatusCode::NOT_FOUND, "NOT_FOUND"))?;
    let previous: Option<String> = sqlx::query_scalar(
        "SELECT request_digest FROM personal_setting_changes
        WHERE owner_id=$1 AND request_id=$2::text::uuid",
    )
    .bind(&access.owner)
    .bind(request)
    .fetch_optional(&mut *access.tx)
    .await?;
    if let Some(old) = previous {
        if old != digest {
            return Err(conflict());
        }
    } else {
        if current != epoch || state == "revoked" {
            return Err(conflict());
        }
        let mut window = None;
        match &input {
            Setting::Window {
                zone,
                days,
                start_minute,
                end_minute,
                ..
            } => {
                if *days == 0 {
                    if zone != "UTC" || *start_minute != 0 || *end_minute != 0 {
                        return Err(AuthError::Invalid.into());
                    }
                } else {
                    if !(1..=127).contains(days)
                        || !(0..=1439).contains(start_minute)
                        || !(0..=1440).contains(end_minute)
                        || start_minute == end_minute
                        || zone.len() > 80
                        || (zone != "UTC" && !zone.contains('/'))
                        || !zone
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b"/_+-".contains(&b))
                        || !sqlx::query_scalar::<_, bool>(
                            "SELECT EXISTS(SELECT FROM pg_timezone_names WHERE name=$1)",
                        )
                        .bind(zone)
                        .fetch_one(&mut *access.tx)
                        .await?
                    {
                        return Err(AuthError::Invalid.into());
                    }
                }
                let revision: i64 =
                    sqlx::query_scalar("SELECT revision FROM personal_gate($1,clock_timestamp())")
                        .bind(&node)
                        .fetch_one(&mut *access.tx)
                        .await?;
                if revision != expected {
                    return Err(conflict());
                }
                window = Some((zone.as_str(), *days, *start_minute, *end_minute));
            }
            Setting::Rate {
                price_version,
                profile,
                minimum,
                ..
            } => {
                if !identifier(price_version) || !identifier(profile) {
                    return Err(AuthError::Invalid.into());
                }
                let (modality, first, output) = minimum.parts();
                sqlx::query(
                    "SELECT generation FROM provider_rate_locks WHERE node_id=$1 FOR UPDATE",
                )
                .bind(&node)
                .fetch_one(&mut *access.tx)
                .await?;
                let revision:Option<i64>=sqlx::query_scalar("SELECT coalesce((SELECT max(revision)
                    FROM provider_rate_revisions r WHERE r.node_id=o.node_id AND r.owner_id=o.owner_id
                    AND r.execution_profile_id=o.execution_profile_id AND r.modality=o.modality),0)
                    FROM provider_owned_offers o WHERE o.node_id=$1 AND o.owner_id=$2 AND o.modality=$3
                    AND o.price_version=$4 AND o.execution_profile_id=$5 AND o.enabled")
                    .bind(&node).bind(&access.owner).bind(modality).bind(price_version).bind(profile)
                    .fetch_optional(&mut *access.tx).await?;
                if revision != Some(expected) {
                    return Err(conflict());
                }
                let saved=sqlx::query("INSERT INTO provider_rate_revisions(node_id,execution_profile_id,modality,
                    revision,owner_id,actor_id,request_key,request_digest,minimum_first,minimum_output)
                    VALUES($1,$2,$3,$4,$5,$6,$7,$8,$9,$10) ON CONFLICT DO NOTHING")
                    .bind(&node).bind(profile).bind(modality).bind(next).bind(&access.owner).bind(&access.user)
                    .bind(format!("personal-settings-{request}")).bind(&digest).bind(first).bind(output)
                    .execute(&mut *access.tx).await?;
                if saved.rows_affected() != 1 {
                    return Err(conflict());
                }
            }
        }
        let saved = sqlx::query(
            "INSERT INTO personal_setting_changes(owner_id,actor_id,request_id,node_id,
            kind,request_digest,revision,zone,days,start_minute,end_minute)
            VALUES($1,$2,$3::text::uuid,$4,$5,$6,$7,$8,$9,$10,$11) ON CONFLICT DO NOTHING",
        )
        .bind(&access.owner)
        .bind(&access.user)
        .bind(request)
        .bind(&node)
        .bind(kind)
        .bind(&digest)
        .bind(next)
        .bind(window.map(|v| v.0))
        .bind(window.map(|v| v.1))
        .bind(window.map(|v| v.2))
        .bind(window.map(|v| v.3))
        .execute(&mut *access.tx)
        .await?;
        if saved.rows_affected() != 1 {
            return Err(conflict());
        }
        crate::events::append(
            &mut access.tx,
            &access.owner,
            &node,
            "supply.settings_changed",
            &digest,
        )
        .await?;
    }
    access.finish().await?;
    Ok(Json(
        serde_json::json!({"node_id":node,"action":kind,"request_id":request,"revision":next.to_string()}),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct RatePage {
    modality: String,
    after: Option<String>,
}
pub(super) async fn rates(
    State(identity): State<Arc<UserIdentity>>,
    Path(node): Path<String>,
    headers: HeaderMap,
    query: Result<Query<RatePage>, QueryRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let mut access = authorize(&identity, &headers, &node).await?;
    let Query(page) = query.map_err(|_| AuthError::Invalid)?;
    if !matches!(page.modality.as_str(), "text" | "transcription")
        || page.after.as_deref().is_some_and(|v| !identifier(v))
    {
        return Err(AuthError::Invalid.into());
    }
    let node_version: i64 = sqlx::query_scalar(
        "SELECT version FROM nodes WHERE node_id=$1 AND owner_id=$2
        AND environment=$3 AND state<>'revoked' FOR SHARE",
    )
    .bind(&node)
    .bind(&access.owner)
    .bind(&access.environment)
    .fetch_optional(&mut *access.tx)
    .await?
    .ok_or(UserApiError(StatusCode::NOT_FOUND, "NOT_FOUND"))?;
    let rows=sqlx::query(r#"SELECT o.*,coalesce(r.revision,0) AS rev,coalesce(r.minimum_first,0) AS minimum_first,
            coalesce(r.minimum_output,0) AS minimum_output,
            provider_rate_allows(o.node_id,o.execution_profile_id,o.modality,o.first_rate,o.output_rate,o.fee_bps) AS meets
        FROM provider_owned_offers o LEFT JOIN LATERAL (
          SELECT revision,minimum_first,minimum_output FROM provider_rate_revisions r WHERE r.node_id=o.node_id
            AND r.owner_id=o.owner_id AND r.execution_profile_id=o.execution_profile_id AND r.modality=o.modality
            ORDER BY revision DESC LIMIT 1) r ON true
        WHERE o.owner_id=$1 AND o.node_id=$2 AND o.modality=$3 AND o.enabled
          AND (o.price_version COLLATE "C")>$4 ORDER BY o.price_version COLLATE "C" LIMIT 17"#)
        .bind(&access.owner).bind(&node).bind(&page.modality).bind(page.after.unwrap_or_default())
        .fetch_all(&mut *access.tx).await?;
    let mut data = Vec::new();
    for row in rows.iter().take(16) {
        let version: String = row.try_get("price_version")?;
        let profile: String = row.try_get("execution_profile_id")?;
        let model: String = row.try_get("model_version_id")?;
        if !identifier(&version) || !identifier(&profile) || !identifier(&model) {
            return Err(AuthError::Unavailable.into());
        }
        data.push(serde_json::json!({"price_version":version,"profile":profile,"model":model,
            "revision":row.try_get::<i64,_>("rev")?.to_string(),"fee_bps":row.try_get::<i32,_>("fee_bps")?,
            "first_rate":row.try_get::<i64,_>("first_rate")?.to_string(),
            "output_rate":row.try_get::<i64,_>("output_rate")?.to_string(),
            "minimum_first":row.try_get::<i64,_>("minimum_first")?.to_string(),
            "minimum_output":row.try_get::<i64,_>("minimum_output")?.to_string(),
            "meets":row.try_get::<bool,_>("meets")?}));
    }
    let next = if rows.len() > 16 {
        Some(data[15]["price_version"].clone())
    } else {
        None
    };
    let response = serde_json::json!({"node_id":node,"node_version":node_version.to_string(),"user_id":access.user,
        "owner_id":access.owner,"modality":page.modality,"data":data,"next_cursor":next});
    access.finish().await?;
    Ok(Json(response))
}
