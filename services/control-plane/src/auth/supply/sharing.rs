//! Provider consent for one dev-only text profile. No browser session, order
//! grant, device settings or operator authority can substitute for this grant.
use super::*;
use orange_protocol::request_digest;
use serde_json::{Value, json};

fn changed() -> UserApiError {
    UserApiError(StatusCode::CONFLICT, "SHARING_CHANGED")
}

async fn access(
    identity: &UserIdentity,
    h: &HeaderMap,
    write: bool,
) -> Result<Access, UserApiError> {
    let a = Access::scoped(identity, h, DesktopScope::Sharing, write).await?;
    if a.environment != "dev" {
        return Err(AuthError::Forbidden.into());
    }
    Ok(a)
}

async fn rates(a: &mut Access, only: Option<&str>) -> Result<Vec<Value>, UserApiError> {
    let rows=sqlx::query("SELECT v.price_version,v.node_id,v.input_price,v.output_price,v.output_limit,v.fee_bps,
        v.execution_profile_id,v.meter_profile_digest,n.region_id,n.version,r.model_version_id,r.model_sha256,t.epoch,coalesce(s.revision,0) AS revision
        FROM text_prices v JOIN nodes n USING(node_id)
        JOIN reviewed_execution_profiles r USING(execution_profile_id)
        JOIN trusted_meter_profiles m ON m.profile_digest=v.meter_profile_digest
        LEFT JOIN personal_supply_policy s ON s.node_id=n.node_id
        CROSS JOIN personal_trial t
        WHERE n.owner_id=$1 AND ($2::text IS NULL OR v.price_version=$2)
          AND n.environment='dev' AND n.state='online' AND v.enabled AND r.enabled AND m.enabled
          AND ((EXISTS(SELECT FROM reviewed_cpu_profiles cpu WHERE cpu.execution_profile_id=v.execution_profile_id) AND NOT EXISTS(SELECT FROM personal_gpu_boards gb WHERE gb.node_id=v.node_id))
             OR personal_gpu_live(v.node_id,v.execution_profile_id,v.meter_profile_digest))
          AND v.admission='development_only' AND coalesce(s.mode,'enabled')='enabled'
          AND NOT t.paused AND t.ends_at>clock_timestamp()
          AND registry_profile_current(r.execution_profile_id)
          AND provider_rate_allows(n.node_id,v.execution_profile_id,'text',v.input_price,v.output_price,v.fee_bps)
        ORDER BY v.price_version LIMIT 101")
        .bind(&a.owner).bind(only).fetch_all(&mut *a.tx).await?;
    let mut rates = vec![];
    for row in rows {
        let text = |name: &str| row.try_get::<String, _>(name);
        let units = |name: &str| row.try_get::<i64, _>(name);
        let mut fields = json!({
            "node_id":text("node_id")?,"region":text("region_id")?,
            "model_version":text("model_version_id")?,"model_sha256":text("model_sha256")?,
            "price_version":text("price_version")?,"input_price":units("input_price")?.to_string(),
            "output_price":units("output_price")?.to_string(),"output_limit":units("output_limit")?,
            "fee_bps":row.try_get::<i32,_>("fee_bps")?,
        });
        fields["rate_group"] = json!(
            request_digest(
                "personal-rate-group-v1",
                &(
                    &a.owner,
                    text("node_id")?,
                    text("execution_profile_id")?,
                    text("meter_profile_digest")?
                )
            )
            .map_err(|_| AuthError::Unavailable)?
        );
        fields["basis"] = json!(
            request_digest(
                "personal-sharing-rate-v1",
                &(
                    &a.user,
                    &a.owner,
                    &fields,
                    units("version")?,
                    units("epoch")?,
                    units("revision")?
                )
            )
            .map_err(|_| AuthError::Unavailable)?
        );
        rates.push(fields);
    }
    Ok(rates)
}

pub(super) async fn list(
    State(identity): State<Arc<UserIdentity>>,
    h: HeaderMap,
    page: Result<Query<Page>, QueryRejection>,
) -> Result<Json<Value>, UserApiError> {
    let mut a = access(&identity, &h, false).await?;
    let Query(page) = page.map_err(|_| AuthError::Invalid)?;
    if page.after.as_deref().is_some_and(|x| !job_grants::id(x)) {
        return Err(AuthError::Invalid.into());
    }
    // Revocation remains available when paused, offline, or past a time window.
    let rows = sqlx::query_scalar::<_, Value>(
        "SELECT jsonb_build_object('source',kind,'source_id',id::text,
       'node_id',node_id,'buyer',buyer,'price_version',pin,'peak_price',peak_price,'free',allow_free,'jobs_left',left_jobs,
       'amount_left',amount::text,'ends_unix',floor(extract(epoch FROM ends))::bigint)
       FROM (
         SELECT 'friend_grant' AS kind,invite_id AS id,node_id,buyer,price_pin AS pin,peak_price,allow_free,
                max_jobs-used_jobs AS left_jobs,max_credits-held-spent AS amount,expires_at AS ends
         FROM personal_invites WHERE provider=$1 AND listing_id IS NULL AND revoked_at IS NULL
         UNION ALL
         SELECT 'public_listing',listing_id,node_id,NULL,price_pin,peak_price,allow_free,
                max_jobs-used_jobs,max_credits-held-spent,ends
         FROM personal_listings WHERE provider=$1 AND stopped IS NULL
       ) visible WHERE ($2::text IS NULL OR id>$2::text::uuid) ORDER BY id LIMIT 33",
    )
    .bind(&a.owner)
    .bind(page.after)
    .fetch_all(&mut *a.tx)
    .await?;
    let next = if rows.len() > 32 {
        rows[31]["source_id"].clone()
    } else {
        Value::Null
    };
    let mut available = rates(&mut a, None).await?;
    let more_rates = available.len() > 100;
    available.truncate(100);
    let until: Option<i64> = sqlx::query_scalar(
        "SELECT floor(extract(epoch FROM ends_at))::bigint FROM personal_trial WHERE NOT paused",
    )
    .fetch_optional(&mut *a.tx)
    .await?;
    let observed = database_time(&mut a.tx).await?;
    let result = json!({"owner_id":a.owner,"user_id":a.user,"sources":rows.into_iter().take(32).collect::<Vec<_>>(),
       "next":next,"rates":available,"more_rates":more_rates,"observed_unix":observed,"trial_until":until});
    a.finish().await?;
    Ok(Json(result))
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Change {
    user_id: String,
    owner_id: String,
    node_id: String,
    confirmed: bool,
    operation: Operation,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields, tag = "action", rename_all = "snake_case")]
enum Operation {
    Grant { buyer: String, terms: Terms },
    Publish { terms: Terms },
    Withdraw { source_id: String },
    Unlist { source_id: String },
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Terms {
    rate: Value,
    #[serde(skip_serializing_if = "Option::is_none")]
    peak_rate: Option<Value>,
    max_jobs: i32,
    max_credits: orange_protocol::Money,
    approve_free: bool,
    ends_unix: i64,
}

pub(super) async fn change(
    State(identity): State<Arc<UserIdentity>>,
    h: HeaderMap,
    body: Result<Json<Change>, JsonRejection>,
) -> Result<Json<Value>, UserApiError> {
    let mut a = access(&identity, &h, true).await?;
    let Json(input) = body.map_err(|_| AuthError::Invalid)?;
    let key = super::super::super::single_write_header(&h, "idempotency-key")
        .filter(|k| job_grants::id(k))
        .ok_or(AuthError::Invalid)?;
    if input.owner_id != a.owner || input.user_id != a.user || !input.confirmed {
        return Err(AuthError::Forbidden.into());
    }
    if !identifier(&input.node_id) {
        return Err(AuthError::Invalid.into());
    }
    let digest =
        request_digest("personal-sharing-change-v1", &input).map_err(|_| AuthError::Invalid)?;
    // Serialize both duplicate requests and concurrent changes to this owner.
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,1443))")
        .bind(&a.owner)
        .execute(&mut *a.tx)
        .await?;
    let prior: Option<(String, String, String)> = sqlx::query_as(
        "SELECT request_digest,action,source_id::text
        FROM personal_sharing_receipts WHERE owner_id=$1 AND request_id=$2::text::uuid",
    )
    .bind(&a.owner)
    .bind(key)
    .fetch_optional(&mut *a.tx)
    .await?;
    let (action, id) = if let Some((previous, kind, id)) = prior {
        if previous != digest {
            return Err(changed());
        }
        (kind, id)
    } else {
        let (kind, id) = apply(&mut a, &input).await?;
        sqlx::query("INSERT INTO personal_sharing_receipts(owner_id,request_id,user_id,action,source_id,request_digest)
            VALUES($1,$2::text::uuid,$3,$4,$5::text::uuid,$6)")
            .bind(&a.owner).bind(key).bind(&a.user).bind(kind).bind(&id).bind(&digest).execute(&mut *a.tx).await?;
        (kind.to_owned(), id)
    };
    // Historical success describes the recorded change only, never current visibility.
    let receipt = json!({"owner_id":a.owner,"user_id":a.user,"request_id":key,"action":action,"source_id":id});
    a.finish().await?;
    Ok(Json(receipt))
}

async fn apply(a: &mut Access, input: &Change) -> Result<(&'static str, String), UserApiError> {
    let node = &input.node_id;
    match &input.operation {
        Operation::Withdraw { source_id } | Operation::Unlist { source_id } => {
            if !job_grants::id(source_id) {
                return Err(AuthError::Invalid.into());
            }
            let (kind, statement) = if matches!(input.operation, Operation::Withdraw { .. }) {
                ("withdraw","UPDATE personal_invites SET revoked_at=clock_timestamp()
                  WHERE provider=$1 AND node_id=$2 AND invite_id=$3::text::uuid AND revoked_at IS NULL AND listing_id IS NULL")
            } else {
                ("unlist","UPDATE personal_listings SET stopped=clock_timestamp()
                  WHERE provider=$1 AND node_id=$2 AND listing_id=$3::text::uuid AND stopped IS NULL")
            };
            let outcome = sqlx::query(statement)
                .bind(&a.owner)
                .bind(node)
                .bind(source_id)
                .execute(&mut *a.tx)
                .await?;
            if outcome.rows_affected() != 1 {
                return Err(changed());
            }
            Ok((kind, source_id.clone()))
        }
        Operation::Grant { terms, .. } | Operation::Publish { terms } => {
            let rate = terms
                .rate
                .get("price_version")
                .and_then(Value::as_str)
                .filter(|v| identifier(v))
                .ok_or(AuthError::Invalid)?;
            let limit = terms.max_credits.0.units();
            let now = database_time(&mut a.tx).await?;
            if !(1..=100000).contains(&terms.max_jobs)
                || limit > 1_000_000_000_000
                || (limit == 0) != terms.approve_free
                || terms.ends_unix <= now
            {
                return Err(AuthError::Invalid.into());
            }
            let until:Option<i64>=sqlx::query_scalar("SELECT floor(extract(epoch FROM ends_at))::bigint FROM personal_trial WHERE NOT paused FOR SHARE")
                .fetch_optional(&mut *a.tx).await?;
            if until.is_none_or(|end| terms.ends_unix > end) {
                return Err(changed());
            }
            sqlx::query("SELECT node_id FROM nodes WHERE node_id=$1 AND owner_id=$2 AND environment='dev' FOR UPDATE")
                .bind(node).bind(&a.owner).fetch_optional(&mut *a.tx).await?.ok_or_else(changed)?;
            let view = rates(a, Some(rate)).await?.pop().ok_or_else(changed)?;
            if view != terms.rate
                || view["node_id"] != *node
                || terms.approve_free != (view["input_price"] == "0" && view["output_price"] == "0")
            {
                return Err(changed());
            }
            let peak = if let Some(upper) = &terms.peak_rate {
                let version = upper
                    .get("price_version")
                    .and_then(Value::as_str)
                    .filter(|v| identifier(v) && *v != rate && !terms.approve_free)
                    .ok_or(AuthError::Invalid)?;
                if upper["node_id"] != *node
                    || rates(a, Some(version)).await?.first() != Some(upper)
                {
                    return Err(changed());
                }
                Some(version)
            } else {
                None
            };
            let (kind, statement, buyer) = if let Operation::Grant { buyer, .. } = &input.operation
            {
                if !identifier(buyer) || *buyer == a.owner {
                    return Err(AuthError::Invalid.into());
                }
                ("grant","INSERT INTO personal_invites(invite_id,provider,node_id,expires_at,max_jobs,max_credits,price_pin,allow_free,peak_price,not_before,buyer)
                   SELECT gen_random_uuid(),$1,$2,to_timestamp($3::bigint),$4,$5,$6,$7,$8,clock_timestamp(),$9
                   FROM users u JOIN owners o ON o.owner_id=u.personal_owner_id
                   WHERE u.personal_owner_id=$9 AND u.active AND o.state='active'
                   ON CONFLICT DO NOTHING RETURNING invite_id::text",Some(buyer))
            } else {
                ("publish","INSERT INTO personal_listings(listing_id,provider,node_id,ends,max_jobs,max_credits,price_pin,allow_free,peak_price)
                   VALUES(gen_random_uuid(),$1,$2,to_timestamp($3::bigint),$4,$5,$6,$7,$8)
                   ON CONFLICT DO NOTHING RETURNING listing_id::text",None)
            };
            let mut insert = sqlx::query_scalar::<_, String>(statement)
                .bind(&a.owner)
                .bind(node)
                .bind(terms.ends_unix)
                .bind(terms.max_jobs)
                .bind(limit)
                .bind(rate)
                .bind(terms.approve_free)
                .bind(peak);
            if let Some(buyer) = buyer {
                insert = insert.bind(buyer)
            }
            let id = insert
                .fetch_optional(&mut *a.tx)
                .await
                .map_err(|err| {
                    if matches!(
                        err.as_database_error().and_then(|e| e.code()).as_deref(),
                        Some("OP501" | "23514")
                    ) {
                        changed()
                    } else {
                        UserApiError::from(err)
                    }
                })?
                .ok_or_else(changed)?;
            Ok((kind, id))
        }
    }
}
