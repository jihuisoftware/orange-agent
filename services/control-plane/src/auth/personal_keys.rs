//! Browser sessions manage credentials; only the automation routes accept them.
use super::*;
use crate::store::Store;
use orange_protocol::personal_keys::{
    KeyStatus, PersonalKeyPage, PersonalKeyView, ReadScope, RegisterPersonalKey,
};
use sqlx::{Postgres, Row, Transaction, postgres::PgRow};
use uuid::Uuid;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Registry {
    Personal,
    Provider,
}

impl Registry {
    fn audit_registered(self) -> &'static str {
        match self {
            Self::Personal => "api_key.registered",
            Self::Provider => "provider_key.registered",
        }
    }
    fn audit_withdrawn(self) -> &'static str {
        match self {
            Self::Personal => "api_key.withdrawn",
            Self::Provider => "provider_key.withdrawn",
        }
    }
    fn for_scope(scope: ReadScope) -> Self {
        match scope {
            ReadScope::Earnings => Self::Provider,
            ReadScope::Wallet | ReadScope::Budgets => Self::Personal,
        }
    }
    pub(super) fn router(self) -> Router<Arc<UserIdentity>> {
        let base = match self {
            Self::Personal => "/api/v1/account/api-keys",
            Self::Provider => "/api/v1/account/earnings-keys",
        };
        Router::new()
            .route(base, axum::routing::get(list))
            .route(
                &format!("{base}/{{key}}"),
                axum::routing::put(register).delete(revoke),
            )
            .route(
                &format!("{base}/{{previous}}/replacements/{{key}}"),
                axum::routing::put(replace),
            )
            .layer(axum::Extension(self))
    }
}

// Both complete SQL statements are compile-time literals. Identifiers never come from a request.
macro_rules! registry_sql {
    ($registry:expr, $head:literal, $($tail:literal),+) => {
        match $registry {
            Registry::Personal => concat!($head, $("public.personal_automation_keys", $tail),+),
            Registry::Provider => concat!($head, $("public.provider_income_keys", $tail),+),
        }
    };
}

fn key_id(value: &str) -> bool {
    Uuid::parse_str(value).is_ok_and(|id| {
        id.get_variant() == uuid::Variant::RFC4122
            && id.get_version_num() == 4
            && id.to_string() == value
    })
}

fn write_intent(
    headers: &HeaderMap,
    identity: &UserIdentity,
    csrf: &str,
    id: &str,
) -> Result<(), UserApiError> {
    check_write(headers, &identity.config.user_origin, csrf)?;
    if !key_id(id)
        || headers.get_all("idempotency-key").iter().count() != 1
        || headers.get("idempotency-key").and_then(|v| v.to_str().ok()) != Some(id)
    {
        return Err(AuthError::Invalid.into());
    }
    Ok(())
}

fn view(row: &PgRow) -> Result<PersonalKeyView, UserApiError> {
    let scope = match row.try_get::<&str, _>("scope")? {
        "earnings:read" => ReadScope::Earnings,
        "wallet:read" => ReadScope::Wallet,
        "budgets:read" => ReadScope::Budgets,
        _ => return Err(AuthError::Unavailable.into()),
    };
    Ok(PersonalKeyView {
        key_id: row.try_get("id")?,
        user_id: row.try_get("user_id")?,
        owner_id: row.try_get("owner_id")?,
        label: row.try_get("label")?,
        scope,
        audience: scope.audience().into(),
        status: if row.try_get::<Option<i64>, _>("revoked_unix")?.is_some() {
            KeyStatus::Revoked
        } else if row.try_get("expired")? {
            KeyStatus::Expired
        } else {
            KeyStatus::Active
        },
        created_at: timestamp(row.try_get("created_unix")?)?,
        expires_at: timestamp(row.try_get("expires_unix")?)?,
    })
}

async fn register(
    axum::Extension(registry): axum::Extension<Registry>,
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path(id): Path<String>,
    body: Result<Json<RegisterPersonalKey>, JsonRejection>,
) -> Result<Json<PersonalKeyView>, UserApiError> {
    issue(registry, &identity, headers, id, None, body).await
}

async fn replace(
    axum::Extension(registry): axum::Extension<Registry>,
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path((previous, id)): Path<(String, String)>,
    body: Result<Json<RegisterPersonalKey>, JsonRejection>,
) -> Result<Json<PersonalKeyView>, UserApiError> {
    issue(registry, &identity, headers, id, Some(previous), body).await
}

async fn issue(
    registry: Registry,
    identity: &UserIdentity,
    headers: HeaderMap,
    id: String,
    previous: Option<String>,
    body: Result<Json<RegisterPersonalKey>, JsonRejection>,
) -> Result<Json<PersonalKeyView>, UserApiError> {
    let mut guard = identity.authenticate(&headers).await?;
    write_intent(&headers, identity, &guard.view().csrf_token, &id)?;
    let Json(req) = body.map_err(|_| AuthError::Invalid)?;
    if Registry::for_scope(req.scope) != registry
        || !req.valid()
        || previous.as_deref().is_some_and(|p| !key_id(p) || p == id)
    {
        return Err(AuthError::Invalid.into());
    }
    let user = guard.view().user_id.clone();
    let owner = guard.view().personal_owner_id.clone();
    let tx = guard.transaction();
    let inserted = sqlx::query(registry_sql!(registry, "WITH instant AS MATERIALIZED (SELECT floor(extract(epoch FROM clock_timestamp()))::bigint AS n)
        INSERT INTO ", "(user_id,key_id,owner_id,verifier,scope,label,ttl_seconds,created_unix,expires_unix,rotated_from)
        SELECT $1,$2::text::uuid,$3,$4,$5,$6,$7,n,n+$7::integer,$8::text::uuid FROM instant ON CONFLICT DO NOTHING"))
        .bind(&user).bind(&id).bind(&owner).bind(&req.verifier).bind(req.scope.as_str()).bind(&req.label)
        .bind(req.ttl_seconds).bind(previous.as_deref()).execute(&mut **tx).await.map_err(|error| {
            if error.as_database_error().and_then(|e|e.code()).as_deref()==Some("OA073"){
                UserApiError(StatusCode::CONFLICT,"KEY_REPLACEMENT_CONFLICT")
            } else { UserApiError::from(error) }
        })?;
    // A prior withdrawal has a NULL verifier. A retry must never turn it back into a credential.
    let row=sqlx::query(registry_sql!(registry, "SELECT key_id::text AS id,user_id,owner_id,scope,label,created_unix,expires_unix,revoked_unix,
        expires_unix<=floor(extract(epoch FROM clock_timestamp())) AS expired
        FROM ", " WHERE user_id=$1 AND key_id=$2::text::uuid AND owner_id=$3 AND verifier=$4
        AND scope=$5 AND label=$6 AND ttl_seconds=$7 AND rotated_from IS NOT DISTINCT FROM $8::text::uuid FOR SHARE"))
        .bind(&user).bind(&id).bind(&owner).bind(&req.verifier).bind(req.scope.as_str()).bind(&req.label)
        .bind(req.ttl_seconds).bind(previous.as_deref()).fetch_optional(&mut **tx).await?.ok_or(UserApiError(StatusCode::CONFLICT,"KEY_REGISTRATION_CONFLICT"))?;
    if inserted.rows_affected() == 1 {
        if let Some(previous) = previous.as_deref() {
            crate::events::append(
                tx,
                &owner,
                previous,
                registry.audit_withdrawn(),
                "replacement",
            )
            .await?;
        }
        crate::events::append(
            tx,
            &owner,
            &id,
            registry.audit_registered(),
            req.scope.as_str(),
        )
        .await?;
        let still_valid:bool=sqlx::query_scalar(registry_sql!(registry, "SELECT k.expires_unix>floor(extract(epoch FROM clock_timestamp()))
            AND (k.rotated_from IS NULL OR p.expires_unix>floor(extract(epoch FROM clock_timestamp())))
            FROM ", " k LEFT JOIN ", " p ON k.user_id=p.user_id AND p.key_id=k.rotated_from
            WHERE k.user_id=$1 AND k.key_id=$2::text::uuid"))
            .bind(&user).bind(&id).fetch_one(&mut **tx).await?;
        if !still_valid {
            return Err(UserApiError(
                StatusCode::CONFLICT,
                "KEY_EXPIRED_DURING_REGISTRATION",
            ));
        }
    }
    let result = view(&row)?;
    guard.finish().await?;
    Ok(Json(result))
}

async fn revoke(
    axum::Extension(registry): axum::Extension<Registry>,
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    Path(id): Path<String>,
) -> Result<StatusCode, UserApiError> {
    let mut guard = identity.authenticate(&headers).await?;
    write_intent(&headers, &identity, &guard.view().csrf_token, &id)?;
    let user = guard.view().user_id.clone();
    let owner = guard.view().personal_owner_id.clone();
    let changed = sqlx::query(registry_sql!(
        registry,
        "INSERT INTO ",
        " AS k(user_id,key_id,owner_id,revoked_unix)
                 VALUES($1,$2::text::uuid,$3,floor(extract(epoch FROM clock_timestamp())))
                 ON CONFLICT(user_id,key_id) DO UPDATE SET revoked_unix=EXCLUDED.revoked_unix
                 WHERE k.revoked_unix IS NULL"
    ))
    .bind(user)
    .bind(&id)
    .bind(&owner)
    .execute(&mut **guard.transaction())
    .await?;
    if changed.rows_affected() == 1 {
        crate::events::append(
            guard.transaction(),
            &owner,
            &id,
            registry.audit_withdrawn(),
            "owner_withdrawal",
        )
        .await?;
    }
    guard.finish().await?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct PageQuery {
    after: Option<String>,
    limit: Option<u16>,
}

async fn list(
    axum::Extension(registry): axum::Extension<Registry>,
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<PageQuery>, QueryRejection>,
) -> Result<Json<PersonalKeyPage>, UserApiError> {
    let mut guard = identity.authenticate(&headers).await?;
    let Query(q) = query.map_err(|_| AuthError::Invalid)?;
    let limit = q.limit.unwrap_or(25);
    if !(1..=100).contains(&limit) || q.after.as_deref().is_some_and(|id| !key_id(id)) {
        return Err(AuthError::Invalid.into());
    }
    let user = guard.view().user_id.clone();
    let owner = guard.view().personal_owner_id.clone();
    let rows=sqlx::query(registry_sql!(registry, "SELECT key_id::text AS id,user_id,owner_id,scope,label,created_unix,expires_unix,revoked_unix,
        expires_unix<=floor(extract(epoch FROM clock_timestamp())) AS expired
        FROM ", " WHERE user_id=$1 AND owner_id=$2 AND verifier IS NOT NULL
        AND ($3::text IS NULL OR key_id>$3::text::uuid) ORDER BY key_id LIMIT $4"))
        .bind(user).bind(owner).bind(q.after).bind(i64::from(limit)+1).fetch_all(&mut **guard.transaction()).await?;
    let data = rows
        .iter()
        .take(usize::from(limit))
        .map(view)
        .collect::<Result<Vec<_>, _>>()?;
    let next_cursor = if rows.len() > usize::from(limit) {
        data.last().map(|k| k.key_id.clone())
    } else {
        None
    };
    guard.finish().await?;
    Ok(Json(PersonalKeyPage { data, next_cursor }))
}

struct KeyRead {
    tx: Transaction<'static, Postgres>,
    user: String,
    owner: String,
    expires: i64,
}
impl KeyRead {
    async fn authorize(
        identity: &UserIdentity,
        headers: &HeaderMap,
        scope: ReadScope,
    ) -> Result<Self, UserApiError> {
        let registry = Registry::for_scope(scope);
        let mut auth = headers.get_all(header::AUTHORIZATION).iter();
        let value = auth
            .next()
            .and_then(|v| v.to_str().ok())
            .and_then(|v| v.strip_prefix("Bearer "))
            .ok_or(AuthError::Unauthenticated)?;
        if auth.next().is_some() || value.len() != 105 || headers.contains_key(header::COOKIE) {
            return Err(AuthError::Unauthenticated.into());
        }
        let (id, secret) = value
            .strip_prefix(match registry {
                Registry::Personal => "oa1.",
                Registry::Provider => "oe1.",
            })
            .and_then(|t| t.split_once('.'))
            .ok_or(AuthError::Unauthenticated)?;
        if !key_id(id) || !orange_protocol::valid_digest(secret) {
            return Err(AuthError::Unauthenticated.into());
        }
        let mut tx = identity.pool.begin().await?;
        let row=sqlx::query(registry_sql!(registry, "SELECT k.user_id,k.owner_id,k.scope,k.expires_unix FROM ", " k
            JOIN users u ON u.user_id=k.user_id AND u.personal_owner_id=k.owner_id
            JOIN owners o ON o.owner_id=k.owner_id WHERE k.key_id=$1::text::uuid AND k.verifier=$2
            AND k.revoked_unix IS NULL AND k.expires_unix>floor(extract(epoch FROM clock_timestamp())) AND u.active AND o.state='active'
            FOR SHARE OF k,u,o")).bind(id).bind(hash_secret(value)).fetch_optional(&mut *tx).await?.ok_or(AuthError::Unauthenticated)?;
        if row.try_get::<&str, _>("scope")? != scope.as_str() {
            return Err(AuthError::Forbidden.into());
        }
        Ok(Self {
            tx,
            user: row.try_get("user_id")?,
            owner: row.try_get("owner_id")?,
            expires: row.try_get("expires_unix")?,
        })
    }
    async fn finish(mut self) -> Result<(), UserApiError> {
        let valid: bool =
            sqlx::query_scalar("SELECT $1::bigint>floor(extract(epoch FROM clock_timestamp()))")
                .bind(self.expires)
                .fetch_one(&mut *self.tx)
                .await?;
        if !valid {
            return Err(AuthError::Unauthenticated.into());
        }
        self.tx.commit().await?;
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct WalletQuery {}

const ACCOUNT_VERSION_HEADER: &str = "orange-account-version";
fn negotiate_account(headers: &HeaderMap) -> Result<(), UserApiError> {
    let mut values = headers.get_all(ACCOUNT_VERSION_HEADER).iter();
    match (values.next(), values.next()) {
        (None, None) => Ok(()),
        (Some(v), None) if v.as_bytes() == b"1" => Ok(()),
        _ => Err(UserApiError(
            StatusCode::NOT_ACCEPTABLE,
            "UNSUPPORTED_ACCOUNT_VERSION",
        )),
    }
}
fn account_response<T: serde::Serialize>(body: T) -> Response {
    let mut response = Json(body).into_response();
    response
        .headers_mut()
        .insert(ACCOUNT_VERSION_HEADER, HeaderValue::from_static("1"));
    response
}

pub(super) async fn wallet(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<WalletQuery>, QueryRejection>,
) -> Result<Response, UserApiError> {
    let mut key = KeyRead::authorize(&identity, &headers, ReadScope::Wallet).await?;
    negotiate_account(&headers)?;
    query.map_err(|_| AuthError::Invalid)?;
    let result = Store::wallet_for_owner(&mut key.tx, &key.user, &key.owner).await?;
    key.finish().await?;
    Ok(account_response(result))
}
pub(super) async fn budgets(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<PageQuery>, QueryRejection>,
) -> Result<Response, UserApiError> {
    let mut key = KeyRead::authorize(&identity, &headers, ReadScope::Budgets).await?;
    negotiate_account(&headers)?;
    let Query(q) = query.map_err(|_| AuthError::Invalid)?;
    let result = Store::budgets_for_owner(
        &mut key.tx,
        &key.user,
        &key.owner,
        q.after.as_deref().unwrap_or(""),
        q.limit.unwrap_or(50),
    )
    .await?;
    key.finish().await?;
    Ok(account_response(result))
}

pub(super) async fn budget_closure(
    State(identity): State<Arc<UserIdentity>>,
    Path(root): Path<String>,
    headers: HeaderMap,
    q: axum::extract::RawQuery,
) -> Result<Response, UserApiError> {
    let mut key = KeyRead::authorize(&identity, &headers, ReadScope::Budgets).await?;
    negotiate_account(&headers)?;
    if q.0.is_some() || !orange_protocol::valid_id(&root) {
        return Err(AuthError::Invalid.into());
    }
    let view = super::budget_closures::scoped_status(&mut key.tx, &key.owner, &root).await?;
    let data = serde_json::json!({"user_id":key.user,"budget":view});
    key.finish().await?;
    Ok(account_response(data))
}

pub(super) async fn earnings(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<PageQuery>, QueryRejection>,
) -> Result<Response, UserApiError> {
    let mut key = KeyRead::authorize(&identity, &headers, ReadScope::Earnings).await?;
    negotiate_account(&headers)?;
    let Query(q) = query.map_err(|_| AuthError::Invalid)?;
    let data = Store::provider_income_for_owner(
        &mut key.tx,
        &key.user,
        &key.owner,
        q.after.as_deref(),
        q.limit.unwrap_or(50),
    )
    .await?;
    key.finish().await?;
    Ok(account_response(data))
}
