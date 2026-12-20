//! Provider metadata and personal admission policy. A control channel is not
//! an offer for a specific model. Never return a buyer, Job, lease or certificate.
use super::*;
use serde::Serialize;
use sqlx::{Postgres, Row, Transaction};
use users::DesktopScope;
#[path = "supply/reviews.rs"]
mod reviews;
#[path = "supply/settings.rs"]
mod settings;
#[path = "supply/sharing.rs"]
mod sharing;
#[path = "supply/statement.rs"]
mod statement;

pub(super) fn router() -> Router<Arc<UserIdentity>> {
    Router::new()
        .route(
            "/network/v1/supply",
            get(sharing::list).post(sharing::change),
        )
        .route(
            "/api/v1/automation/delivery-reviews",
            get(reviews::list).post(reviews::respond),
        )
        .route("/api/v1/automation/supply", get(list))
        .route("/api/v1/automation/supply-statement", get(statement::list))
        .route(
            "/api/v1/automation/supply/{node}/settings",
            axum::routing::put(settings::write),
        )
        .route(
            "/api/v1/automation/supply/{node}/rates",
            get(settings::rates),
        )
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
    grant: String,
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
        } else if headers
            .get(header::AUTHORIZATION)
            .is_some_and(|v| v.as_bytes().starts_with(b"Bearer oi1."))
        {
            DesktopScope::Interrupt
        } else if headers
            .get(header::AUTHORIZATION)
            .is_some_and(|v| v.as_bytes().starts_with(b"Bearer ow1."))
        {
            DesktopScope::Settings
        } else {
            DesktopScope::Supply
        };
        Self::scoped(identity, headers, scope, write).await
    }

    async fn scoped(
        identity: &UserIdentity,
        headers: &HeaderMap,
        scope: DesktopScope,
        write: bool,
    ) -> Result<Self, UserApiError> {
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
        if write
            && !matches!(
                scope,
                DesktopScope::Control
                    | DesktopScope::Interrupt
                    | DesktopScope::Review
                    | DesktopScope::Sharing
            )
        {
            return Err(AuthError::Forbidden.into());
        }
        Ok(Self {
            tx,
            scope,
            grant: id.to_owned(),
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
    #[serde(skip_serializing_if = "Option::is_none")]
    interrupt_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    settings: Option<settings::Settings>,
    #[serde(skip)]
    attempt: Option<String>,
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
          g.local_state,g.window_open,g.zone,g.days,g.start_minute,g.end_minute,g.revision AS window_revision,
          coalesce(p.mode,'enabled') AS mode,coalesce(p.revision,0) AS revision,
          CASE WHEN s.node_id IS NULL THEN 'unseen'
               WHEN s.expires_at<=t.now OR s.last_seen_at<=t.now-interval '45 seconds' THEN 'expired'
               WHEN s.last_seen_at>t.now OR c.node_id IS NULL OR NOT c.active OR c.not_before>t.now OR c.expires_at<=t.now
                 OR NOT worker_control_path_allowed(n.node_id,s.session_id,s.certificate_sha256) THEN 'untrusted'
               ELSE 'live' END AS link,
          coalesce(s.reported_capability_snapshot_id IS NOT NULL AND s.reported_capability_snapshot_id<>''
              AND s.execution_control_version=2 AND s.renewal_version=1 AND s.input_artifacts_version=1
              AND s.output_version=1 AND s.cpu_cleanup_version=1,false) AS verified,
          coalesce(s.last_seen_at>p.changed_at AND NOT EXISTS (
              SELECT FROM personal_supply_changes ch JOIN worker_model_cleanup_receipts rec
                ON rec.attempt_id=ch.interrupt_attempt
              WHERE ch.node_id=n.node_id AND ch.interrupt_attempt IS NOT NULL AND rec.created_at>=s.last_seen_at
          ),false) AS refreshed,
          a.attempt_id,a.session_id,a.connection_epoch,a.lease_id,a.fencing_token,a.supervisor_instance_id,
          j.execution_state AS job_state,
          coalesce(j.execution_state='running' AND j.settlement_state='pending'
              AND a.supervisor_instance_id IS NOT NULL AND a.renewal_sequence>0
              AND EXISTS(SELECT FROM quote_execution_plans plan
                         WHERE plan.quote_id=j.quote_id AND plan.target_node_id=n.node_id AND
                            (EXISTS(SELECT FROM reviewed_cpu_profiles prof WHERE prof.execution_profile_id=plan.execution_profile_id)
                             OR EXISTS(SELECT FROM reviewed_gpu_profiles g WHERE g.execution_profile_id=plan.execution_profile_id AND g.node_id=n.node_id)))
              AND NOT EXISTS(SELECT FROM job_response_commits cmt WHERE cmt.job_id=j.job_id),false) AS interruptible,
          CASE WHEN a.node_id IS NULL THEN 'idle'
               WHEN a.state='unknown' OR a.session_id IS DISTINCT FROM s.session_id OR a.connection_epoch IS DISTINCT FROM s.connection_epoch
                 OR a.lease_expires_at<=t.now OR a.policy_generation<>n.policy_generation
                 OR (a.state='offered' AND a.ack_deadline<=t.now) THEN 'unknown'
               WHEN a.state='offered' THEN 'offered' ELSE 'running' END AS work
      FROM nodes n CROSS JOIN instant t CROSS JOIN LATERAL public.personal_gate(n.node_id,t.now) g
      LEFT JOIN personal_supply_policy p ON p.node_id=n.node_id AND p.owner_id=n.owner_id
      LEFT JOIN worker_sessions s ON s.node_id=n.node_id
      LEFT JOIN worker_credentials c ON c.node_id=n.node_id AND c.certificate_sha256=s.certificate_sha256 AND c.enrollment_user_id=$2
      LEFT JOIN worker_execution_attempts a ON a.node_id=n.node_id AND a.state IN ('offered','started','unknown')
      LEFT JOIN jobs j ON j.job_id=a.job_id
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
        let attempt: Option<String> = row.try_get("attempt_id")?;
        let interrupt = access.scope == DesktopScope::Interrupt;
        let stopping =
            interrupt && row.try_get::<Option<&str>, _>("job_state")? == Some("cancelling");
        let occupancy = match row.try_get::<&str, _>("work")? {
            "idle" => "idle",
            "offered" if connection == "live" && state == "online" => "offered",
            "running" if connection == "live" && state == "online" => {
                if stopping {
                    "stopping"
                } else {
                    "running"
                }
            }
            _ => "unknown",
        };
        let eligibility = settings::Settings::read(&row)?;
        let free = eligibility.allows()
            && state == "online"
            && connection == "live"
            && occupancy == "idle"
            && row.try_get::<bool, _>("verified")?;
        let ready = free && mode == "enabled";
        let can_resume = free
            && mode != "enabled"
            && row.try_get::<bool, _>("refreshed")?
            && access.scope == DesktopScope::Control;
        // No buyer identifiers, lease or execution IDs leave this boundary.
        // A refresh mints the same intent only for this login and exact attempt.
        let interrupt_token = if interrupt
            && occupancy == "running"
            && row.try_get::<bool, _>("verified")?
            && row.try_get::<bool, _>("interruptible")?
        {
            Some(
                orange_protocol::request_digest(
                    "personal.interrupt.v1",
                    &(
                        &access.grant,
                        &access.owner,
                        &node_id,
                        row.try_get::<i64, _>("version")?.to_string(),
                        row.try_get::<i64, _>("revision")?.to_string(),
                        &attempt,
                        row.try_get::<String, _>("session_id")?,
                        row.try_get::<i64, _>("connection_epoch")?.to_string(),
                        row.try_get::<String, _>("lease_id")?,
                        row.try_get::<i64, _>("fencing_token")?.to_string(),
                        row.try_get::<String, _>("supervisor_instance_id")?,
                    ),
                )
                .map_err(|_| AuthError::Unavailable)?,
            )
        } else {
            None
        };
        data.push(Device {
            settings: (access.scope == DesktopScope::Settings).then_some(eligibility),
            interrupt_token,
            attempt,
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
    #[serde(default, deserialize_with = "present_token")]
    interrupt_token: Option<String>,
    expected_revision: String,
    node_version: String,
}
fn present_token<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<String>, D::Error> {
    String::deserialize(d).map(Some)
}

fn stale() -> UserApiError {
    UserApiError(StatusCode::CONFLICT, "SUPPLY_EXECUTION_CHANGED")
}

// The provider owns the locked device, not the buyer's account. Only the
// currently granted attempt can move a pending Job to cancelling. Cleanup
// remains responsible for releasing the hold and closing the attempt.
async fn interrupt(
    access: &mut Access,
    node: &str,
    device: &Device,
    token: &str,
) -> Result<(), UserApiError> {
    if device.interrupt_token.as_deref() != Some(token) {
        return Err(stale());
    }
    let attempt = device.attempt.as_deref().ok_or_else(stale)?;
    let target = sqlx::query(
        "SELECT j.job_id,j.owner_id,j.root_budget_id FROM worker_execution_attempts a
        JOIN jobs j USING(job_id) WHERE a.attempt_id=$1 AND a.node_id=$2 AND a.state='started'",
    )
    .bind(attempt)
    .bind(node)
    .fetch_optional(&mut *access.tx)
    .await?
    .ok_or_else(stale)?;
    let job: String = target.try_get("job_id")?;
    let buyer: String = target.try_get("owner_id")?;
    sqlx::query("SELECT root_budget_id FROM budget_roots WHERE root_budget_id=$1 FOR SHARE")
        .bind(target.try_get::<String, _>("root_budget_id")?)
        .fetch_one(&mut *access.tx)
        .await?;
    sqlx::query("SELECT job_id FROM jobs WHERE job_id=$1 FOR UPDATE")
        .bind(&job)
        .fetch_one(&mut *access.tx)
        .await?;
    sqlx::query("SELECT attempt_id FROM worker_execution_attempts WHERE attempt_id=$1 FOR UPDATE")
        .bind(attempt)
        .fetch_one(&mut *access.tx)
        .await?;
    // Re-read the exact lease and credentials after any lock wait.
    let fresh = devices(access, "", Some(node))
        .await?
        .pop()
        .ok_or_else(stale)?;
    if fresh.interrupt_token.as_deref() != Some(token) || fresh.attempt != device.attempt {
        return Err(stale());
    }
    let changed = sqlx::query(
        "UPDATE jobs SET execution_state='cancelling'
        WHERE job_id=$1 AND owner_id=$2 AND execution_state='running' AND settlement_state='pending'
          AND EXISTS(SELECT FROM worker_execution_attempts a WHERE a.job_id=$1 AND a.attempt_id=$3
                     AND a.state='started' AND a.lease_expires_at>clock_timestamp())
          AND NOT EXISTS(SELECT FROM job_response_commits c WHERE c.job_id=$1)",
    )
    .bind(&job)
    .bind(&buyer)
    .bind(attempt)
    .execute(&mut *access.tx)
    .await?;
    if changed.rows_affected() != 1 {
        return Err(stale());
    }
    let digest = orange_protocol::request_digest("supply.cancel_requested.v1", &(attempt, &job))
        .map_err(|_| AuthError::Unavailable)?;
    crate::events::append(
        &mut access.tx,
        &buyer,
        &job,
        "job.cancel_requested",
        &digest,
    )
    .await?;
    Ok(())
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
    let stopping = input.action == "interrupt";
    if stopping != (access.scope == DesktopScope::Interrupt) {
        return Err(AuthError::Forbidden.into());
    }
    if stopping != input.interrupt_token.is_some()
        || input
            .interrupt_token
            .as_deref()
            .is_some_and(|s| !orange_protocol::valid_digest(s))
    {
        return Err(AuthError::Invalid.into());
    }
    let mode = match input.action.as_str() {
        "pause" | "interrupt" => "paused",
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
            || row.try_get::<Option<String>, _>("interrupt_token")? != input.interrupt_token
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
            || (!stopping && current.mode == mode)
        {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_VERSION_CHANGED"));
        }
        if current.node_state == "revoked" || (mode == "enabled" && !current.can_resume) {
            return Err(UserApiError(StatusCode::CONFLICT, "SUPPLY_HEALTH_REQUIRED"));
        }
        let target = if let Some(token) = input.interrupt_token.as_deref() {
            interrupt(&mut access, &node, &current, token).await?;
            current.attempt.as_deref()
        } else {
            None
        };
        let result=sqlx::query("INSERT INTO personal_supply_changes(owner_id,user_id,request_id,node_id,action,prior_revision,node_version,applied_revision,interrupt_attempt,interrupt_token)
            VALUES($1,$2,$3::text::uuid,$4,$5,$6,$7,$6+1,$8,$9) ON CONFLICT DO NOTHING")
            .bind(&access.owner).bind(&access.user).bind(request).bind(&node).bind(&input.action).bind(prior).bind(epoch).bind(target).bind(&input.interrupt_token)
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
            if stopping {
                "supply.interrupt_requested"
            } else {
                "supply.policy_changed"
            },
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
