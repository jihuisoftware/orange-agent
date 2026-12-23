//! Explicit limits for one original UTC reservation month. Amounts use development microcredits.
use super::*;

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct SetCap {
    expected_version: String,
    limit_microcredits: Money,
}

async fn view(g: &mut UserSessionGuard, org: &str, period: &str) -> Result<Value, UserApiError> {
    let value:Option<Value>=sqlx::query_scalar("SELECT jsonb_build_object('organization_id',organization_id,'period',period,'version',revision::text,
        'limit_microcredits',limit_amount::text,'consumed_microcredits',consumed::text) FROM organization_compute_period_caps WHERE organization_id=$1 AND period=$2")
        .bind(org).bind(period).fetch_optional(&mut **g.transaction()).await?;
    Ok(value.unwrap_or_else(|| json!({"organization_id":org,"period":period,"version":"0","limit_microcredits":null,"consumed_microcredits":null})))
}

pub(crate) async fn get(
    State(i): State<Arc<UserIdentity>>,
    Path((org, period)): Path<(String, String)>,
    h: HeaderMap,
    raw: axum::extract::RawQuery,
) -> Result<Json<Value>, UserApiError> {
    let mut g = i.authenticate(&h).await?;
    if !matches!(
        role(&mut g, &org, false).await?,
        TeamRole::Owner | TeamRole::Admin | TeamRole::Billing
    ) {
        return Err(TeamError::Forbidden.into());
    }
    if raw.0.is_some() || !valid_period(&period) {
        return Err(TeamError::Invalid.into());
    }
    let result = view(&mut g, &org, &period).await?;
    g.finish().await?;
    Ok(Json(result))
}

pub(crate) async fn set(
    State(i): State<Arc<UserIdentity>>,
    Path((org, period)): Path<(String, String)>,
    h: HeaderMap,
    raw: axum::extract::RawQuery,
    body: Result<Json<SetCap>, JsonRejection>,
) -> Result<Json<Value>, UserApiError> {
    let (mut g, key) = super::super::team_management::write(&i, &h, None).await?;
    let operator = role(&mut g, &org, true).await?;
    let Json(p) = body.map_err(|_| TeamError::Invalid)?;
    if raw.0.is_some() || !valid_period(&period) {
        return Err(TeamError::Invalid.into());
    }
    let expected = number(&p.expected_version)?;
    let limit = p.limit_microcredits.0.units();
    let who = g.view().user_id.clone();
    let op = "team.compute_period_limit";
    let digest =
        orange_protocol::request_digest(op, &(&period, &p)).map_err(|_| TeamError::Invalid)?;
    if let Some(original) =
        crate::team::prior::<Value>(g.transaction(), &who, &org, op, &key, &digest).await?
    {
        g.finish().await?;
        return Ok(Json(original));
    }
    if operator != TeamRole::Owner {
        let ceiling: Option<i64> = policy_row(&mut g, &org).await?.try_get("owner_ceiling")?;
        if !ceiling.is_some_and(|n| limit <= n) {
            return Err(TeamError::Forbidden.into());
        }
    }
    sqlx::query("SELECT lock_organization_compute_period($1,$2)")
        .bind(&org)
        .bind(&period)
        .execute(&mut **g.transaction())
        .await?;
    let before=sqlx::query("SELECT revision,limit_amount,consumed::text AS consumed,
        to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM') AS current_month FROM organization_compute_period_caps WHERE organization_id=$1 AND period=$2 FOR UPDATE")
        .bind(&org).bind(&period).fetch_one(&mut **g.transaction()).await?;
    if before.try_get::<String, _>("current_month")? > period {
        return Err(UserApiError(StatusCode::CONFLICT, "PERIOD_CLOSED"));
    }
    if before.try_get::<i64, _>("revision")? != expected {
        return Err(TeamError::Version.into());
    }
    let facts = sqlx::query(include_str!("team_monthly_usage.sql"))
        .bind(&org)
        .bind(&period)
        .fetch_one(&mut **g.transaction())
        .await?;
    let incomplete = || UserApiError(StatusCode::SERVICE_UNAVAILABLE, "MONTHLY_USAGE_INCOMPLETE");
    let amount = |key| -> Result<i128, UserApiError> {
        facts
            .try_get::<String, _>(key)?
            .parse::<i128>()
            .map_err(|_| incomplete())
    };
    let consumed = amount("reserved_microcredits")?
        .checked_add(amount("spent_microcredits")?)
        .ok_or_else(incomplete)?;
    let cached: Option<String> = before.try_get("consumed")?;
    if facts.try_get::<i64, _>("missing_facts")? != 0
        || cached.is_some_and(|v| v != consumed.to_string())
    {
        return Err(incomplete());
    }
    if consumed > i128::from(limit) {
        return Err(UserApiError(
            StatusCode::CONFLICT,
            "PERIOD_LIMIT_BELOW_USAGE",
        ));
    }
    if before.try_get::<Option<i64>, _>("limit_amount")? != Some(limit) {
        sqlx::query("UPDATE organization_compute_period_caps SET limit_amount=$3,consumed=$4::bigint,revision=revision+1 WHERE organization_id=$1 AND period=$2")
            .bind(&org).bind(&period).bind(limit).bind(i64::try_from(consumed).map_err(|_|incomplete())?).execute(&mut **g.transaction()).await?;
        crate::team::audit(
            g.transaction(),
            &org,
            &who,
            "budget.period_limit_changed",
            &period,
            &digest,
        )
        .await?;
    }
    let outcome = view(&mut g, &org, &period).await?;
    crate::team::record(g.transaction(), &who, &org, op, &key, &digest, &outcome).await?;
    g.finish().await?;
    Ok(Json(outcome))
}
