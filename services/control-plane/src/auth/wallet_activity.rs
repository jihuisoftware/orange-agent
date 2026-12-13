//! Only the signed-in person's ledger legs. No provider/buyer identifiers,
//! raw business keys, case IDs, task bodies, hosted URLs or credentials.
use super::*;
use serde::Serialize;
use sqlx::Row;
use users::DesktopScope;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Filter {
    after: Option<String>,
    category: Option<String>,
}

#[derive(Serialize)]
struct Change {
    bucket: String,
    delta: String,
}
#[derive(Serialize)]
struct Refund {
    refund_id: String,
    currency: String,
    amount_minor: String,
    held_microcredits: String,
    state: String,
}
#[derive(Serialize)]
struct Movement {
    reference: String,
    related_reference: Option<String>,
    recorded_unix: String,
    kind: String,
    net_microcredits: String,
    changes: Vec<Change>,
    order_id: Option<String>,
    refund: Option<Refund>,
}
fn inconsistent() -> UserApiError {
    UserApiError(
        StatusCode::SERVICE_UNAVAILABLE,
        "WALLET_HISTORY_INCONSISTENT",
    )
}

fn movement(row: &sqlx::postgres::PgRow) -> Result<Movement, UserApiError> {
    let buckets: Vec<String> = row.try_get("buckets")?;
    let amounts: Vec<i64> = row.try_get("amounts")?;
    if buckets.len() != amounts.len() || buckets.is_empty() || buckets.len() > 8 {
        return Err(inconsistent());
    }
    let net: i128 = amounts.iter().map(|v| i128::from(*v)).sum();
    let changes: Vec<Change> = buckets
        .into_iter()
        .zip(amounts)
        .map(|(bucket, n)| Change {
            bucket,
            delta: n.to_string(),
        })
        .collect();
    let order_id: Option<String> = row.try_get("order_id")?;
    let kind: String = row.try_get("kind")?;
    let refund = if let Some(refund_id) = row.try_get::<Option<String>, _>("refund_id")? {
        let held: i64 = row.try_get("held_units")?;
        let state: String = row.try_get("refund_state")?;
        if order_id.is_none() || !valid_id(&refund_id) || held <= 0 {
            return Err(inconsistent());
        }
        let hold = kind == "refund_hold";
        let amount = if hold { held } else { -held };
        let expected = if hold {
            -held
        } else if state == "succeeded" {
            0
        } else {
            held
        };
        let delta = |key: &str| {
            changes
                .iter()
                .find(|c| c.bucket == key)
                .map(|c| c.delta.as_str())
                .unwrap_or("0")
        };
        if delta("purchased:refund-held") != amount.to_string()
            || delta("purchased:available") != expected.to_string()
            || net != i128::from(amount) + i128::from(expected)
        {
            return Err(inconsistent());
        }
        Some(Refund {
            refund_id,
            currency: row.try_get("currency")?,
            amount_minor: row.try_get::<i64, _>("amount_minor")?.to_string(),
            held_microcredits: held.to_string(),
            state,
        })
    } else {
        None
    };
    if matches!(kind.as_str(), "reservation" | "release" | "income_release") && net != 0 {
        return Err(inconsistent());
    }
    Ok(Movement {
        reference: row.try_get("reference")?,
        recorded_unix: row.try_get::<i64, _>("recorded_unix")?.to_string(),
        related_reference: row.try_get("related_reference")?,
        kind,
        order_id,
        refund,
        net_microcredits: net.to_string(),
        changes,
    })
}

pub(super) async fn list(
    State(identity): State<Arc<UserIdentity>>,
    headers: HeaderMap,
    query: Result<Query<Filter>, QueryRejection>,
) -> Result<Json<serde_json::Value>, UserApiError> {
    let scope = DesktopScope::Activity;
    let (grant, verifier) = job_pairing::application(&headers, scope)?;
    let Query(filter) = query.map_err(|_| AuthError::Invalid)?;
    let category = filter.category.as_deref().unwrap_or("all");
    if !matches!(category, "all" | "refunds")
        || filter.after.as_deref().is_some_and(|s| !job_grants::id(s))
    {
        return Err(AuthError::Invalid.into());
    }
    let mut g = identity.finance_guard(grant, &verifier, scope).await?;
    let owner = g.view().personal_owner_id.clone();
    let user = g.view().user_id.clone();
    // All wallet writers take this row before posting. Read the lots after
    // obtaining the lock so a wait cannot combine two committed versions.
    let w=sqlx::query("SELECT gift,earned,purchased,reserved_gift,reserved_earned,reserved_purchased,pending_earned
        FROM wallets WHERE owner_id=$1 FOR SHARE").bind(&owner).fetch_one(&mut **g.transaction()).await?;
    let held: i64 = sqlx::query_scalar(
        "SELECT coalesce(sum(refund_held),0)::bigint FROM test_purchase_lots WHERE owner_id=$1",
    )
    .bind(&owner)
    .fetch_one(&mut **g.transaction())
    .await?;
    if held < 0 || held > w.try_get::<i64, _>("reserved_purchased")? {
        return Err(inconsistent());
    }
    let mut balances = serde_json::Map::new();
    for key in [
        "gift",
        "earned",
        "purchased",
        "reserved_gift",
        "reserved_earned",
        "reserved_purchased",
        "pending_earned",
    ] {
        balances.insert(key.into(), w.try_get::<i64, _>(key)?.to_string().into());
    }
    balances.insert("refund_held".into(), held.to_string().into());
    let rows = sqlx::query(include_str!("wallet_activity.sql"))
        .bind(&owner)
        .bind(&user)
        .bind(filter.after.as_deref())
        .bind(category == "refunds")
        .fetch_all(&mut **g.transaction())
        .await?;
    if !rows
        .first()
        .ok_or_else(inconsistent)?
        .try_get::<bool, _>("valid_cursor")?
    {
        return Err(UserApiError(
            StatusCode::NOT_FOUND,
            "WALLET_CURSOR_UNAVAILABLE",
        ));
    }
    let mut data = Vec::new();
    for row in rows.iter().take(16) {
        if row.try_get::<Option<&str>, _>("reference")?.is_some() {
            data.push(movement(row)?);
        }
    }
    let next = if rows.len() > 16 {
        data.last().map(|v| v.reference.clone())
    } else {
        None
    };
    g.finish().await?;
    Ok(Json(
        serde_json::json!({"scope":scope.name(),"owner_id":owner,"user_id":user,"category":category,
        "balances":balances,"data":data,"next_cursor":next}),
    ))
}
