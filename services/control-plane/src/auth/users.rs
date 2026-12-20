use super::{
    oidc::{OidcProvider, ProviderConfig},
    *,
};
use orange_protocol::user::UserSessionView;
use serde::Deserialize;
use sqlx::{PgPool, Postgres, Row, Transaction};
use std::sync::Arc;
use uuid::Uuid;
pub const USER_COOKIE: &str = "__Host-orange-user";
pub const USER_FLOW_COOKIE: &str = "__Host-orange-user-flow";
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct UserOidcConfig {
    pub issuer: String,
    pub client_id: String,
    pub client_secret: String,
    pub user_origin: String,
    pub required_acr: String,
    pub environment: String,
}
#[derive(Clone)]
pub struct UserIdentity {
    pub pool: PgPool,
    pub config: Arc<UserOidcConfig>,
    provider: OidcProvider,
    pub confluence_sources: crate::confluence::registry::Sources,
    pub notion_sources: crate::notion::registry::Sources,
    pub repository_sources: crate::repo_connector::registry::Sources,
    pub s3_sources: crate::s3_sources::Sources,
    pub pg_sources: crate::pg_view_sources::Sources,
}
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum DesktopScope {
    Job,
    Supply,
    Control,
    Interrupt,
    Settings,
    Statement,
    Review,
    Sharing,
    Order,
    TextResult,
    TextCancel,
    TextStream,
    Media,
    Checkout,
    Refund,
    Activity,
}
impl DesktopScope {
    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Job => "jobs:read",
            Self::Supply => "supply:read",
            Self::Control => "supply:manage",
            Self::Interrupt => "supply:interrupt",
            Self::Settings => "supply:settings",
            Self::Statement => "supply:statement",
            Self::Review => "delivery:review",
            Self::Sharing => "supply:sharing",
            Self::Order => "text:order",
            Self::TextResult => "text:result",
            Self::TextCancel => "text:cancel",
            Self::TextStream => "text:stream",
            Self::Media => "media:manage",
            Self::Checkout => "checkout:test",
            Self::Refund => "refund:test",
            Self::Activity => "wallet:activity",
        }
    }
    pub(super) fn prefix(self) -> &'static str {
        match self {
            Self::Job => "oj1.",
            Self::Supply => "os1.",
            Self::Control => "oc1.",
            Self::Interrupt => "oi1.",
            Self::Settings => "ow1.",
            Self::Statement => "oh1.",
            Self::Review => "od1.",
            Self::Sharing => "ox1.",
            Self::Order => "ot1.",
            Self::TextResult => "oy1.",
            Self::TextCancel => "oz1.",
            Self::TextStream => "of1.",
            Self::Media => "om1.",
            Self::Checkout => "op1.",
            Self::Refund => "or1.",
            Self::Activity => "ov1.",
        }
    }
    fn browser_hash(self, browser: &str) -> String {
        let tag = match self {
            Self::Job => "desktop-job",
            Self::Supply => "desktop-supply",
            Self::Control => "desktop-supply-control",
            Self::Interrupt => "desktop-supply-interrupt",
            Self::Settings => "desktop-supply-settings",
            Self::Statement => "desktop-supply-statement",
            Self::Review => "desktop-delivery-review",
            Self::Sharing => "desktop-supply-sharing",
            Self::Order => "desktop-text-order",
            Self::TextResult => "desktop-text-result",
            Self::TextCancel => "desktop-text-cancel",
            Self::TextStream => "desktop-text-stream",
            Self::Media => "desktop-media",
            Self::Checkout => "desktop-test-checkout",
            Self::Refund => "desktop-test-refund",
            Self::Activity => "desktop-wallet-activity",
        };
        hash_secret(&format!("{tag}/v1/{browser}"))
    }
    fn parse(value: &str) -> Result<Self, AuthError> {
        match value {
            "jobs:read" => Ok(Self::Job),
            "supply:read" => Ok(Self::Supply),
            "supply:manage" => Ok(Self::Control),
            "supply:interrupt" => Ok(Self::Interrupt),
            "supply:settings" => Ok(Self::Settings),
            "supply:statement" => Ok(Self::Statement),
            "delivery:review" => Ok(Self::Review),
            "supply:sharing" => Ok(Self::Sharing),
            "text:order" => Ok(Self::Order),
            "text:result" => Ok(Self::TextResult),
            "text:cancel" => Ok(Self::TextCancel),
            "text:stream" => Ok(Self::TextStream),
            "media:manage" => Ok(Self::Media),
            "checkout:test" => Ok(Self::Checkout),
            "refund:test" => Ok(Self::Refund),
            "wallet:activity" => Ok(Self::Activity),
            _ => Err(AuthError::Invalid),
        }
    }
}
pub(super) enum LoginOutcome {
    Web(String),
    Desktop {
        id: String,
        proof: String,
        scope: DesktopScope,
    },
}

pub struct UserLoginStart {
    pub authorization_url: String,
    pub browser_secret: String,
}
/// Holds current session/user authority through the same transaction as the domain operation.
pub struct UserSessionGuard {
    transaction: Transaction<'static, Postgres>,
    view: UserSessionView,
    desktop_deadline: Option<i64>,
}
impl UserSessionGuard {
    pub fn view(&self) -> &UserSessionView {
        &self.view
    }
    pub(crate) fn transaction(&mut self) -> &mut Transaction<'static, Postgres> {
        &mut self.transaction
    }
    pub async fn finish(mut self) -> Result<UserSessionView, AuthError> {
        let live:bool=sqlx::query_scalar("SELECT NOT revoked AND idle_expires_at>FLOOR(EXTRACT(EPOCH FROM clock_timestamp()))::bigint AND absolute_expires_at>FLOOR(EXTRACT(EPOCH FROM clock_timestamp()))::bigint FROM user_sessions WHERE session_id=$1")
            .bind(&self.view.session_id).fetch_one(&mut *self.transaction).await?;
        if let Some(deadline) = self.desktop_deadline
            && database_time(&mut self.transaction).await? >= deadline
        {
            return Err(AuthError::Unauthenticated);
        }
        if !live {
            return Err(AuthError::Unauthenticated);
        }
        self.transaction.commit().await?;
        Ok(self.view)
    }
}
impl UserIdentity {
    pub async fn revocation_context(
        &self,
        headers: &HeaderMap,
    ) -> Result<orange_protocol::user::SessionRevocationContext, AuthError> {
        let hash = hash_secret(&cookie(headers, USER_COOKIE)?);
        let csrf: Option<String> = sqlx::query_scalar(
            "SELECT csrf_token FROM user_sessions WHERE token_hash=$1 AND NOT revoked",
        )
        .bind(hash)
        .fetch_optional(&self.pool)
        .await?;
        Ok(orange_protocol::user::SessionRevocationContext {
            csrf_token: csrf.ok_or(AuthError::Unauthenticated)?,
        })
    }
    pub async fn discover(pool: PgPool, config: UserOidcConfig) -> Result<Self, AuthError> {
        if !matches!(
            config.environment.as_str(),
            "dev" | "staging" | "production"
        ) || config.required_acr.is_empty()
        {
            return Err(AuthError::Invalid);
        }
        let provider = OidcProvider::discover(ProviderConfig {
            issuer: config.issuer.clone(),
            client_id: config.client_id.clone(),
            client_secret: config.client_secret.clone(),
            origin: config.user_origin.clone(),
            callback_path: "/api/v1/auth/callback".into(),
            development: config.environment == "dev",
        })
        .await?;
        Ok(Self {
            pool,
            config: Arc::new(config),
            pg_sources: Default::default(),
            s3_sources: Default::default(),
            repository_sources: Default::default(),
            notion_sources: Default::default(),
            confluence_sources: Default::default(),
            provider,
        })
    }
    pub async fn start(&self) -> Result<UserLoginStart, AuthError> {
        self.begin_login(None).await
    }
    pub(super) async fn begin_login(
        &self,
        pairing: Option<(&str, &str, DesktopScope)>,
    ) -> Result<UserLoginStart, AuthError> {
        let auth = self.provider.start(&self.config.required_acr)?;
        let browser = random_secret();
        // Prior services only compare hash_secret(browser). A context prefix
        // containing '/' cannot be supplied through the cookie alphabet.
        let browser_hash = if let Some((_, _, scope)) = pairing {
            scope.browser_hash(&browser)
        } else {
            hash_secret(&browser)
        };
        sqlx::query("INSERT INTO user_auth_flows(state_hash,browser_hash,nonce,pkce_verifier,expires_at,job_pairing_id,job_pairing_verifier,desktop_scope) VALUES($1,$2,$3,$4,FLOOR(EXTRACT(EPOCH FROM clock_timestamp()))::bigint+300,$5::text::uuid,$6,$7)")
            .bind(hash_secret(&auth.state)).bind(browser_hash).bind(auth.nonce).bind(auth.verifier).bind(pairing.map(|p|p.0)).bind(pairing.map(|p|p.1)).bind(pairing.map_or(DesktopScope::Job,|p|p.2).name()).execute(&self.pool).await?;
        Ok(UserLoginStart {
            authorization_url: auth.authorization_url,
            browser_secret: browser,
        })
    }
    pub async fn callback(
        &self,
        state: &str,
        code: &str,
        browser: &str,
    ) -> Result<String, AuthError> {
        match self.complete_login(state, code, browser, false).await? {
            LoginOutcome::Web(token) => Ok(token),
            LoginOutcome::Desktop { .. } => Err(AuthError::Unauthenticated),
        }
    }
    pub(super) async fn complete_login(
        &self,
        state: &str,
        code: &str,
        browser: &str,
        allow_pairing: bool,
    ) -> Result<LoginOutcome, AuthError> {
        if state.len() > 256 || code.is_empty() || code.len() > 4096 {
            return Err(AuthError::Invalid);
        }
        let flow=sqlx::query("DELETE FROM user_auth_flows WHERE state_hash=$1 AND ((job_pairing_id IS NULL AND browser_hash=$2) OR (job_pairing_id IS NOT NULL AND $4::boolean AND browser_hash=CASE desktop_scope WHEN 'jobs:read' THEN $3 WHEN 'supply:read' THEN $5 WHEN 'supply:manage' THEN $6 WHEN 'supply:interrupt' THEN $7 WHEN 'supply:settings' THEN $8 WHEN 'supply:statement' THEN $9 WHEN 'text:order' THEN $10 WHEN 'checkout:test' THEN $11 WHEN 'wallet:activity' THEN $12 WHEN 'text:result' THEN $13 WHEN 'text:cancel' THEN $14 WHEN 'text:stream' THEN $15 WHEN 'media:manage' THEN $16 WHEN 'delivery:review' THEN $17 WHEN 'supply:sharing' THEN $18 WHEN 'refund:test' THEN $19 END)) AND expires_at>FLOOR(EXTRACT(EPOCH FROM clock_timestamp()))::bigint RETURNING nonce,pkce_verifier,job_pairing_id::text AS pairing,job_pairing_verifier,desktop_scope")
            .bind(hash_secret(state)).bind(hash_secret(browser)).bind(DesktopScope::Job.browser_hash(browser)).bind(allow_pairing).bind(DesktopScope::Supply.browser_hash(browser)).bind(DesktopScope::Control.browser_hash(browser)).bind(DesktopScope::Interrupt.browser_hash(browser)).bind(DesktopScope::Settings.browser_hash(browser)).bind(DesktopScope::Statement.browser_hash(browser)).bind(DesktopScope::Order.browser_hash(browser)).bind(DesktopScope::Checkout.browser_hash(browser)).bind(DesktopScope::Activity.browser_hash(browser)).bind(DesktopScope::TextResult.browser_hash(browser)).bind(DesktopScope::TextCancel.browser_hash(browser)).bind(DesktopScope::TextStream.browser_hash(browser)).bind(DesktopScope::Media.browser_hash(browser)).bind(DesktopScope::Review.browser_hash(browser)).bind(DesktopScope::Sharing.browser_hash(browser)).bind(DesktopScope::Refund.browser_hash(browser)).fetch_optional(&self.pool).await?.ok_or(AuthError::Unauthenticated)?;
        let claims = self
            .provider
            .exchange(code, flow.try_get("pkce_verifier")?, flow.try_get("nonce")?)
            .await?;
        if claims.acr() != Some(self.config.required_acr.as_str()) {
            return Err(AuthError::Context);
        }
        let auth_time = claims.auth_time().ok_or(AuthError::Context)?;
        let mut tx = self.pool.begin().await?;
        let now: i64 =
            sqlx::query_scalar("SELECT FLOOR(EXTRACT(EPOCH FROM clock_timestamp()))::bigint")
                .fetch_one(&mut *tx)
                .await?;
        if auth_time < now - 900 || auth_time > now + 30 || claims.expires_at() <= now {
            return Err(AuthError::Context);
        }
        sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,0))")
            .bind(format!(
                "orange.user.identity:{}:{}",
                claims.issuer(),
                claims.subject()
            ))
            .execute(&mut *tx)
            .await?;
        let user=sqlx::query("SELECT u.user_id,u.active,w.state FROM users u JOIN owners w ON w.owner_id=u.personal_owner_id WHERE u.issuer=$1 AND u.subject=$2 FOR UPDATE OF u FOR SHARE OF w")
            .bind(claims.issuer()).bind(claims.subject()).fetch_optional(&mut *tx).await?;
        let user_id = if let Some(user) = user {
            if !user.try_get::<bool, _>("active")?
                || user.try_get::<String, _>("state")? != "active"
            {
                return Err(AuthError::Forbidden);
            }
            user.try_get::<String, _>("user_id")?
        } else {
            let id = Uuid::new_v4().to_string();
            sqlx::query("INSERT INTO owners(owner_id) VALUES($1)")
                .bind(&id)
                .execute(&mut *tx)
                .await?;
            sqlx::query("INSERT INTO wallets(owner_id) VALUES($1)")
                .bind(&id)
                .execute(&mut *tx)
                .await?;
            sqlx::query(
                "INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES($1,$2,$3,$1)",
            )
            .bind(&id)
            .bind(claims.issuer())
            .bind(claims.subject())
            .execute(&mut *tx)
            .await?;
            id
        };
        let token = random_secret();
        let session = Uuid::new_v4().to_string();
        let pairing: Option<String> = flow.try_get("pairing")?;
        let absolute = claims
            .expires_at()
            .min(now + if pairing.is_some() { 600 } else { 8 * 3600 });
        sqlx::query("INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at) VALUES($1,$2,$3,$4,$5,$6,$7)")
            .bind(hash_secret(&token)).bind(&session).bind(&user_id).bind(random_secret()).bind(auth_time).bind((now+900).min(absolute)).bind(absolute).execute(&mut *tx).await?;
        sqlx::query("INSERT INTO user_auth_audit(event_id,user_id,session_id,event_type,occurred_at) VALUES($1,$2,$3,'session.established',$4)").bind(Uuid::new_v4().to_string()).bind(&user_id).bind(&session).bind(now).execute(&mut *tx).await?;
        let result = if let Some(id) = pairing {
            // Only a new, short-lived session backs this grant. Never deliver
            // its cookie or CSRF token to either the desktop or browser.
            let scope = DesktopScope::parse(flow.try_get("desktop_scope")?)?;
            let proof = Uuid::new_v4().simple().to_string();
            let verifier: String = flow.try_get("job_pairing_verifier")?;
            sqlx::query("DELETE FROM personal_job_pairings WHERE pairing_id IN
                (SELECT pairing_id FROM personal_job_pairings WHERE NOT accepted AND expires_unix<=$1
                 ORDER BY expires_unix LIMIT 32 FOR UPDATE SKIP LOCKED)")
                .bind(now).execute(&mut *tx).await?;
            let inserted=sqlx::query("INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,proof_hash,expires_unix,desktop_scope)
                SELECT $1::text::uuid,$2,user_id,personal_owner_id,$3,$4,$5,$7 FROM users WHERE user_id=$6
                AND NOT EXISTS (SELECT 1 FROM personal_job_grants WHERE grant_id=$1::text::uuid)
                ON CONFLICT DO NOTHING")
                .bind(&id).bind(&session).bind(verifier).bind(hash_secret(&proof)).bind(absolute.min(now+180)).bind(&user_id).bind(scope.name())
                .execute(&mut *tx).await?;
            if inserted.rows_affected() != 1 {
                return Err(AuthError::Invalid);
            }
            LoginOutcome::Desktop { id, proof, scope }
        } else {
            LoginOutcome::Web(token)
        };
        tx.commit().await?;
        Ok(result)
    }
    /// Resolves HTTP identity and CSRF before creating a nonserializable storage
    /// actor. Storage rechecks this session and current ACL after every object I/O.
    pub async fn artifact_actor(
        &self,
        headers: &HeaderMap,
        write: bool,
    ) -> Result<crate::artifacts::ArtifactActor, AuthError> {
        let guard = self.authenticate(headers).await?;
        if write {
            check_write(headers, &self.config.user_origin, &guard.view().csrf_token)?;
        }
        let actor = crate::artifacts::ArtifactActor::from_verified_session(guard.view(), write);
        guard.finish().await?;
        Ok(actor)
    }
    pub async fn authenticate(&self, headers: &HeaderMap) -> Result<UserSessionGuard, AuthError> {
        let token = hash_secret(&cookie(headers, USER_COOKIE)?);
        let mut tx = self.pool.begin().await?;
        let row=sqlx::query("SELECT s.*,u.personal_owner_id FROM user_sessions s JOIN users u USING(user_id) JOIN owners w ON w.owner_id=u.personal_owner_id WHERE s.token_hash=$1 AND NOT s.revoked AND u.active AND w.state='active' FOR UPDATE OF s FOR SHARE OF u,w")
            .bind(&token).fetch_optional(&mut *tx).await?.ok_or(AuthError::Unauthenticated)?;
        // A request queued behind another transaction cannot renew an expired session.
        let now = super::database_time(&mut tx).await?;
        let expires = super::renewed_idle_deadline(
            now,
            row.try_get("idle_expires_at")?,
            row.try_get("absolute_expires_at")?,
        )
        .ok_or(AuthError::Unauthenticated)?;
        sqlx::query("UPDATE user_sessions SET idle_expires_at=$2 WHERE token_hash=$1")
            .bind(token)
            .bind(expires)
            .execute(&mut *tx)
            .await?;
        let view = UserSessionView {
            session_id: row.try_get("session_id")?,
            user_id: row.try_get("user_id")?,
            personal_owner_id: row.try_get("personal_owner_id")?,
            csrf_token: row.try_get("csrf_token")?,
            expires_at: timestamp(expires)?,
        };
        Ok(UserSessionGuard {
            transaction: tx,
            view,
            desktop_deadline: None,
        })
    }
    pub async fn revoke_self(&self, headers: &HeaderMap) -> Result<(), AuthError> {
        let hash = hash_secret(&cookie(headers, USER_COOKIE)?);
        let mut tx = self.pool.begin().await?;
        let row = sqlx::query("SELECT * FROM user_sessions WHERE token_hash=$1 FOR UPDATE")
            .bind(&hash)
            .fetch_optional(&mut *tx)
            .await?
            .ok_or(AuthError::Unauthenticated)?;
        check_write(
            headers,
            &self.config.user_origin,
            &row.try_get::<String, _>("csrf_token")?,
        )?;
        if !row.try_get::<bool, _>("revoked")? {
            sqlx::query("UPDATE user_sessions SET revoked=TRUE WHERE token_hash=$1")
                .bind(hash)
                .execute(&mut *tx)
                .await?;
            sqlx::query("INSERT INTO user_auth_audit(event_id,user_id,session_id,event_type,occurred_at) VALUES($1,$2,$3,'session.revoked',FLOOR(EXTRACT(EPOCH FROM clock_timestamp()))::bigint)")
                .bind(Uuid::new_v4().to_string()).bind(row.try_get::<String,_>("user_id")?).bind(row.try_get::<String,_>("session_id")?).execute(&mut *tx).await?;
        }
        tx.commit().await?;
        Ok(())
    }
}

impl UserIdentity {
    // Only called after parsing the dedicated bearer. Hold revocation locks for
    // this operation only. A merchant round-trip requires a new grant check.
    pub(super) async fn finance_guard(
        &self,
        grant: &str,
        verifier: &str,
        scope: DesktopScope,
    ) -> Result<UserSessionGuard, AuthError> {
        if !matches!(
            scope,
            DesktopScope::Activity | DesktopScope::Checkout | DesktopScope::Refund
        ) || (matches!(scope, DesktopScope::Checkout | DesktopScope::Refund)
            && self.config.environment != "dev")
        {
            return Err(AuthError::Forbidden);
        }
        self.paired_guard(grant, verifier, scope).await
    }

    pub(super) async fn result_guard(
        &self,
        grant: &str,
        verifier: &str,
    ) -> Result<UserSessionGuard, AuthError> {
        self.paired_guard(grant, verifier, DesktopScope::TextResult)
            .await
    }

    pub(super) async fn cancellation_guard(
        &self,
        grant: &str,
        verifier: &str,
    ) -> Result<UserSessionGuard, AuthError> {
        self.paired_guard(grant, verifier, DesktopScope::TextCancel)
            .await
    }

    pub(super) async fn stream_guard(
        &self,
        grant: &str,
        verifier: &str,
    ) -> Result<UserSessionGuard, AuthError> {
        self.paired_guard(grant, verifier, DesktopScope::TextStream)
            .await
    }
    async fn paired_guard(
        &self,
        grant: &str,
        verifier: &str,
        scope: DesktopScope,
    ) -> Result<UserSessionGuard, AuthError> {
        let mut tx = self.pool.begin().await?;
        if scope == DesktopScope::TextCancel {
            sqlx::query("SET TRANSACTION ISOLATION LEVEL SERIALIZABLE")
                .execute(&mut *tx)
                .await?;
            sqlx::query("SET LOCAL lock_timeout='3s'")
                .execute(&mut *tx)
                .await?;
        } else if scope == DesktopScope::TextStream {
            // Bound contention even before the stream handler receives its
            // guard. Dropping an HTTP future alone does not cancel a PG wait.
            sqlx::query("SET LOCAL lock_timeout='750ms'")
                .execute(&mut *tx)
                .await?;
        }
        let row = sqlx::query(
            "SELECT g.user_id,g.owner_id,g.session_id,
             least(s.idle_expires_at,s.absolute_expires_at,g.expires_unix) AS deadline
          FROM personal_job_grants g JOIN personal_job_pairings p ON p.pairing_id=g.grant_id
             AND p.session_id=g.session_id AND p.user_id=g.user_id AND p.owner_id=g.owner_id
             AND p.accepted AND p.verifier=g.verifier AND p.desktop_scope=g.desktop_scope
          JOIN user_sessions s ON s.session_id=g.session_id AND s.user_id=g.user_id
          JOIN users u ON u.user_id=g.user_id AND u.personal_owner_id=g.owner_id
          JOIN owners o ON o.owner_id=g.owner_id
          WHERE g.grant_id=$1::text::uuid AND g.verifier=$2 AND g.desktop_scope=$3
            AND NOT g.revoked AND NOT s.revoked AND u.active AND o.state='active'
          FOR SHARE OF g,p,s,u,o",
        )
        .bind(grant)
        .bind(verifier)
        .bind(scope.name())
        .fetch_optional(&mut *tx)
        .await?
        .ok_or(AuthError::Unauthenticated)?;
        let deadline: i64 = row.try_get("deadline")?;
        if database_time(&mut tx).await? >= deadline {
            return Err(AuthError::Unauthenticated);
        }
        Ok(UserSessionGuard {
            transaction: tx,
            desktop_deadline: Some(deadline),
            view: UserSessionView {
                user_id: row.try_get("user_id")?,
                personal_owner_id: row.try_get("owner_id")?,
                session_id: row.try_get("session_id")?,
                expires_at: timestamp(deadline)?,
                csrf_token: String::new(),
            },
        })
    }
}
