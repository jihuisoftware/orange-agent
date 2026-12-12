//! Provider metadata and personal admission policy. A control channel is not
//! an offer for a specific model. Never return a buyer, Job, lease or certificate.
use super::*;
use serde::Serialize;
use sqlx::{Postgres, Row, Transaction};
use users::DesktopScope;

pub(super) fn router() -> Router<Arc<UserIdentity>> {
    Router::new()
        .route("/api/v1/automation/supply", get(list))
        .route(
            "/api/v1/automation/supply/{node}",
            axum::routing::put(change),
        )
}

struct Access {
    tx: Transaction<'static, Postgres>,
    environment: String,
    owner: String,
    user: String,
    expiry: i64,
    scope: DesktopScope,
}
impl Access {
    async fn open(
        identity: &UserIdentity,
        headers: &HeaderMap,
        write: bool,
    ) -> Result<Self, UserApiError> {
        let scope = if headers
            .get(header::AUTHORIZATION)
            .is_some_and(|v| v.as_bytes().starts_with(b"Bearer oc1."))
        {
            DesktopScope::Control
        } else {
            DesktopScope::Supply
        };
        let (id, hash) = job_pairing::application(headers, scope)?;
        let mut tx = identity.pool.begin().await?;
        let row=sqlx::query("SELECT g.owner_id,g.user_id,least(g.expires_unix,s.idle_expires_at,s.absolute_expires_at) AS expiry
            FROM personal_job_grants g JOIN personal_job_pairings p ON p.pairing_id=g.grant_id
            AND p.session_id=g.session_id AND p.user_id=g.user_id AND p.owner_id=g.owner_id
            AND p.accepted AND p.desktop_scope=g.desktop_scope AND p.verifier=g.verifier
            JOIN user_sessions s ON s.session_id=g.session_id AND s.user_id=g.user_id
            JOIN users u ON u.user_id=g.user_id AND u.personal_owner_id=g.owner_id
            JOIN owners o ON o.owner_id=g.owner_id WHERE g.grant_id=$1::text::uuid AND g.verifier=$2
            AND g.desktop_scope=$3 AND NOT g.revoked AND NOT s.revoked AND u.active AND o.state='active'
            FOR SHARE OF g,p,s,u,o")
            .bind(id).bind(hash).bind(scope.name()).fetch_optional(&mut *tx).await?.ok_or(AuthError::Unauthenticated)?;
        let expiry = row.try_get("expiry")?;
        if database_time(&mut tx).await? >= expiry {
            return Err(AuthError::Unauthenticated.into());
        }
        if write && scope != DesktopScope::Control {
            return Err(AuthError::Forbidden.into());
        }
        Ok(Self {
            tx,
            scope,
            expiry,
            environment: identity.config.environment.clone(),
            owner: row.try_get("owner_id")?,
            user: row.try_get("user_id")?,
        })
    }
    async fn finish(mut self) -> Result<(), UserApiError> {
        if database_time(&mut self.tx).await? >= self.expiry {
            return Err(AuthError::Unauthenticated.into());
        }
        self.tx.commit().await?;
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Page {
    after: Option<String>,
}
#[derive(Serialize)]
struct Device {
    node_id: String,
    region: String,
    node_state: String,
    connection: &'static str,
    occupancy: &'static str,
    mode: String,
    revision: String,
    node_version: String,
    ready: bool,
    can_resume: bool,
}
fn identifier(value: &str) -> bool {
    valid_id(value) && !matches!(value, "." | "..")
}

async fn devices(
    access: &mut Access,
    after: &str,
    only: Option<&str>,
) -> Result<Vec<Device>, UserApiError> {
    let rows=sqlx::query(r#"WITH instant AS MATERIALIZED (SELECT clock_timestamp() AS now)
      SELECT n.node_id,n.region_id,n.state,n.version,
          coalesce(p.mode,'enabled') AS mode,coalesce(p.revision,0) AS revision,
          CASE WHEN s.node_id IS NULL THEN 'unseen'
               WHEN s.expires_at<=t.now OR s.last_seen_at<=t.now-interval '45 seconds' THEN 'expired'
               WHEN s.last_seen_at>t.now OR c.node_id IS NULL OR NOT c.active OR c.not_before>t.now OR c.expires_at<=t.now
                 OR NOT worker_control_path_allowed(n.node_id,s.session_id,s.certificate_sha256) THEN 'untrusted'
               ELSE 'live' END AS link,
          coalesce(s.reported_capability_snapshot_id IS NOT NULL AND s.reported_capability_snapshot_id<>''
              AND s.execution_control_version=2 AND s.renewal_version=1 AND s.input_artifacts_version=1
              AND s.output_version=1 AND s.cpu_cleanup_version=1,false) AS verified,
          coalesce(s.last_seen_at>p.changed_at,false) AS refreshed,
          CASE WHEN a.node_id IS NULL THEN 'idle'
               WHEN a.state='unknown' OR a.session_id IS DISTINCT FROM s.session_id OR a.connection_epoch IS DISTINCT FROM s.connection_epoch
                 OR a.lease_expires_at<=t.now OR a.policy_generation<>n.policy_generation
                 OR (a.state='offered' AND a.ack_deadline<=t.now) THEN 'unknown'
               WHEN a.state='offered' THEN 'offered' ELSE 'running' END AS work
      FROM nodes n CROSS JOIN instant t
      LEFT JOIN personal_supply_policy p ON p.node_id=n.node_id AND p.owner_id=n.owner_id
      LEFT JOIN worker_sessions s ON s.node_id=n.node_id
      LEFT JOIN worker_credentials c ON c.node_id=n.node_id AND c.certificate_sha256=s.certificate_sha256 AND c.enrollment_user_id=$2
      LEFT JOIN worker_execution_attempts a ON a.node_id=n.node_id AND a.state IN ('offered','started','unknown')
      WHERE n.owner_id=$1 AND n.environment=$5 AND n.node_id>$3 AND ($4::text IS NULL OR n.node_id=$4)
      ORDER BY n.node_id LIMIT 17"#)
      .bind(&access.owner).bind(&access.user).bind(after).bind(only).bind(&access.environment).fetch_all(&mut *access.tx).await?;
    let mut data = Vec::new();
    for row in rows {
        let node_id: String = row.try_get("node_id")?;
        let region: String = row.try_get("region_id")?;
        if !identifier(&node_id) || !valid_id(&region) {
            return Err(AuthError::Unavailable.into());
        }
        let state: String = row.try_get("state")?;
        let mode: String = row.try_get("mode")?;
        let connection = match row.try_get::<&str, _>("link")? {
            "live" => "live",
            "unseen" => "unseen",
            "expired" => "expired",
            _ => "untrusted",
        };
        let occupancy = match row.try_get::<&str, _>("work")? {
            "idle" => "idle",
            "offered" if connection == "live" && state == "online" => "offered",
            "running" if connection == "live" && state == "online" => "running",
            _ => "unknown",
        };
        let free = state == "online"
            && connection == "live"
            && occupancy == "idle"
            && row.try_get::<bool, _>("verified")?;
        let ready = free && mode == "enabled";
        let can_resume = free
            && mode != "enabled"
            && row.try_get::<bool, _>("refreshed")?
            && access.scope == DesktopScope::Control;
        data.push(Device {
            node_id,
            region,
            node_state: state,
            connection,
            occupancy,
            mode,
            ready,
            can_resume,
            revision: row.try_get::<i64, _>("revision")?.to_string(),
            node_version: row.try_get::<i64, _>("version")?.to_string(),
        });
    }
    Ok(data)
}

async fn list(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<Page>, QueryRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let Query(q) = query.map_err(|_| AuthError::Invalid)?;
    if q.after.as_deref().is_some_and(|v| !identifier(v)) {
        return Err(AuthError::Invalid.into());
    }
    let mut access = Access::open(&identity, &headers, false).await?;
    let mut data = devices(&mut access, q.after.as_deref().unwrap_or(""), None).await?;
    let next = if data.len() > 16 {
        data.truncate(16);
        data.last().map(|d| d.node_id.clone())
    } else {
        None
    };
    let response = serde_json::json!({"user_id":access.user,"owner_id":access.owner,"scope":access.scope.name(),"data":data,"next_cursor":next});
    access.finish().await?;
    Ok(Json(response))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Mutation {
    action: String,
    expected_revision: String,
    node_version: String,
}
fn version(text: &str) -> Result<i64, UserApiError> {
    text.parse::<i64>()
        .ok()
        .filter(|n| *n >= 0 && n.to_string() == text)
        .ok_or_else(|| AuthError::Invalid.into())
}
async fn change(
    State(identity): State<Arc<UserIdentity>>,
    Path(node): Path<String>,
    headers: HeaderMap,
    body: Result<Json<Mutation>, JsonRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let mut access = Access::open(&identity, &headers, true).await?;
    let Json(input) = body.map_err(|_| AuthError::Invalid)?;
    let request = super::super::single_write_header(&headers, "idempotency-key")
        .filter(|k| job_grants::id(k))
        .ok_or(AuthError::Invalid)?;
    let prior = version(&input.expected_revision)?;
    let epoch = version(&input.node_version)?;
    if !identifier(&node) || epoch == 0 || prior == i64::MAX {
        return Err(AuthError::Invalid.into());
    }
    let mode = match input.action.as_str() {
        "pause" => "paused",
        "drain" => "draining",
        "resume" => "enabled",
        _ => return Err(AuthError::Invalid.into()),
    };
    sqlx::query(
        "SELECT node_id FROM nodes WHERE node_id=$1 AND owner_id=$2 AND environment=$3 FOR UPDATE",
    )
    .bind(&node)
    .bind(&access.owner)
    .bind(&access.environment)
    .fetch_optional(&mut *access.tx)
    .await?
    .ok_or(UserApiError(StatusCode::NOT_FOUND, "NOT_FOUND"))?;
    if database_time(&mut access.tx).await? >= access.expiry {
        return Err(AuthError::Unauthenticated.into());
    }
    let old = sqlx::query(
        "SELECT * FROM personal_supply_changes WHERE owner_id=$1 AND request_id=$2::text::uuid",
    )
    .bind(&access.owner)
    .bind(request)
    .fetch_optional(&mut *access.tx)
    .await?;
    if let Some(row) = old {
        if row.try_get::<String, _>("node_id")? != node
            || row.try_get::<String, _>("user_id")? != access.user
            || row.try_get::<String, _>("action")? != input.action
            || row.try_get::<i64, _>("prior_revision")? != prior
            || row.try_get::<i64, _>("node_version")? != epoch
        {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_INTENT_CONFLICT"));
        }
    } else {
        let current = devices(&mut access, "", Some(&node))
            .await?
            .pop()
            .ok_or(AuthError::Unavailable)?;
        if current.revision != input.expected_revision
            || current.node_version != input.node_version
            || current.mode == mode
        {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_VERSION_CHANGED"));
        }
        if current.node_state == "revoked" || (mode == "enabled" && !current.can_resume) {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_HEALTH_REQUIRED"));
        }
        let result=sqlx::query("INSERT INTO personal_supply_changes(owner_id,user_id,request_id,node_id,action,prior_revision,node_version,applied_revision)
            VALUES($1,$2,$3::text::uuid,$4,$5,$6,$7,$6+1) ON CONFLICT DO NOTHING")
            .bind(&access.owner).bind(&access.user).bind(request).bind(&node).bind(&input.action).bind(prior).bind(epoch)
            .execute(&mut *access.tx).await?;
        if result.rows_affected() != 1 {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_INTENT_CONFLICT"));
        }
        let result=sqlx::query("INSERT INTO personal_supply_policy(node_id,owner_id,mode,revision) VALUES($1,$2,$3,$4)
          ON CONFLICT(node_id) DO UPDATE SET mode=excluded.mode,revision=excluded.revision,changed_at=clock_timestamp()
          WHERE personal_supply_policy.owner_id=excluded.owner_id AND personal_supply_policy.revision=excluded.revision-1")
          .bind(&node).bind(&access.owner).bind(mode).bind(prior+1).execute(&mut *access.tx).await?;
        if result.rows_affected() != 1 {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_VERSION_CHANGED"));
        }
        crate::events::append(
            &mut access.tx,
            &access.owner,
            &node,
            "supply.policy_changed",
            mode,
        )
        .await?;
        if mode == "enabled"
            && !devices(&mut access, "", Some(&node))
                .await?
                .pop()
                .is_some_and(|d| d.ready)
        {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_HEALTH_REQUIRED"));
        }
    }
    access.finish().await?;
    Ok(Json(
        serde_json::json!({"request_id":request,"node_id":node,"action":input.action,"revision":(prior+1).to_string()}),
    ))
}
