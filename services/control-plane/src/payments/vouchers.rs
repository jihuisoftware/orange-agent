//! Personal USD sandbox. Voucher issuance is an offline operator action.
//! The authenticated client supplies a bearer code, never the amount or bucket.
mod returns;
use super::*;
use crate::{auth::routes::checkout_access, store::Store};
use axum::{extract::Request, middleware::Next};
use serde_json::json;
use uuid::Uuid;

const HEADER: &str = "x-orange-ledger";
const USD: &str = "usd-micro-v1";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Market {
    Official,
    Independent,
}

impl Market {
    pub fn ledger_header(self) -> &'static str {
        match self {
            Self::Official => USD,
            Self::Independent => "usd-micro-independent-v1",
        }
    }
}

pub async fn market(pool: &PgPool) -> Result<Option<Market>, Error> {
    match sqlx::query_scalar::<_, i16>("SELECT market_fee_bps FROM personal_usd_sandbox")
        .fetch_optional(pool)
        .await?
    {
        None => Ok(None),
        Some(500) => Ok(Some(Market::Official)),
        Some(0) => Ok(Some(Market::Independent)),
        Some(_) => Err(Error::Mismatch),
    }
}

pub async fn check_unit(market: Option<Market>, req: Request, next: Next) -> Response {
    let expected = market.map(Market::ledger_header);
    let path = req.uri().path();
    // Hosted Checkout navigates a browser, which has no desktop ledger
    // header. An explicitly supplied header must still match, even here.
    let browser_return = req.method() == axum::http::Method::GET
        && path == super::desktop::RETURN_PATH
        && !req.headers().contains_key(HEADER);
    if !browser_return && (path.starts_with("/api/v1/automation/") || path.starts_with("/network/"))
    {
        let supplied = req.headers().get_all(HEADER);
        let matches = if let Some(version) = expected {
            supplied.iter().count() == 1 && supplied.iter().next().is_some_and(|v| v == version)
        } else {
            supplied.iter().next().is_none()
        };
        if !matches {
            return private(
                (
                    StatusCode::CONFLICT,
                    Json(json!({"code":"LEDGER_UNIT_MISMATCH"})),
                )
                    .into_response(),
            );
        }
    }
    let mut response = next.run(req).await;
    if let Some(version) = expected {
        response
            .headers_mut()
            .insert(HEADER, axum::http::HeaderValue::from_static(version));
    }
    response
}

fn digest(code: &str) -> Result<String, Error> {
    let raw = code.strip_prefix("OC-").ok_or(Error::Invalid)?;
    if raw.len() != 32 || !raw.bytes().all(|v| v.is_ascii_hexdigit()) {
        return Err(Error::Invalid);
    }
    Ok(auth::hash_secret(&raw.to_ascii_lowercase()))
}

pub async fn operator(store: &Store, args: &[String]) -> Result<serde_json::Value, Error> {
    let mut tx = store.pool().begin().await?;
    sqlx::query(
        "SELECT pg_advisory_xact_lock_shared(hashtextextended('personal-trial-operator',84))",
    )
    .execute(&mut *tx)
    .await?;
    if !sqlx::query_scalar::<_, bool>("SELECT personal_writer_current()")
        .fetch_one(&mut *tx)
        .await?
    {
        return Err(Error::AuthorityUnavailable);
    }
    sqlx::query("SET LOCAL lock_timeout='3s'")
        .execute(&mut *tx)
        .await?;
    // Offline metadata can be visible in business records. Never persist a
    // bearer voucher pasted into a batch, sale reference or channel receipt.
    if args
        .iter()
        .any(|v| v.to_ascii_uppercase().contains("OC-") && v.len() >= 35)
    {
        return Err(Error::Invalid);
    }
    let result = match args {
        [cmd, id] if cmd == "void" => returns::void_card(&mut tx, id).await?,
        [cmd, sale] if cmd == "inspect" => returns::inspect(&mut tx, sale).await?,
        [cmd, batch] if cmd == "report" => {
            sqlx::query_scalar::<_, serde_json::Value>(include_str!("vouchers/report.sql"))
                .bind(batch)
                .fetch_optional(&mut *tx)
                .await?
                .ok_or(Error::NotFound)?
        }
        [cmd, sale, request, cents] if cmd == "hold" => {
            returns::process(&mut tx, sale, request, cents, None).await?
        }
        [cmd, sale, request, cents, status, reference] if cmd == "finish" => {
            returns::process(&mut tx, sale, request, cents, Some((status, reference))).await?
        }
        [action] if matches!(action.as_str(), "init" | "init-independent") => {
            let fee: i16 = if action == "init" { 500 } else { 0 };
            sqlx::query("INSERT INTO personal_usd_sandbox (market_fee_bps) VALUES ($1)")
                .bind(fee)
                .execute(&mut *tx)
                .await?;
            json!({"unit":USD,"fee_bps":fee})
        }
        [action, kind, dollars, batch] if action == "issue" => {
            let dollars = dollars
                .parse::<i64>()
                .ok()
                .filter(|n| matches!(n, 5 | 10 | 20 | 50 | 100))
                .ok_or(Error::Invalid)?;
            let code = format!("OC-{}", Uuid::new_v4().simple());
            let id = Uuid::new_v4().to_string();
            sqlx::query(
                "INSERT INTO personal_vouchers(voucher_id,code_digest,batch,kind,usd_micros)
                VALUES ($1::text::uuid,$2,$3,$4,$5)",
            )
            .bind(&id)
            .bind(digest(&code)?)
            .bind(batch)
            .bind(kind)
            .bind(dollars * 1_000_000)
            .execute(&mut *tx)
            .await?;
            json!({"voucher_id":id,"code":code,"usd_micros":(dollars*1_000_000).to_string(),"kind":kind})
        }
        [action, id, sale, cost] if action == "activate" => {
            returns::lock_card(&mut tx, id).await?;
            returns::require_live(&mut tx, id).await?;
            let cost = cost.parse::<i64>().map_err(|_| Error::Invalid)?;
            sqlx::query(
                "INSERT INTO personal_voucher_activations(voucher_id,sale_ref,channel_cost_micros)
                VALUES($1::text::uuid,$2,$3) ON CONFLICT (voucher_id) DO NOTHING",
            )
            .bind(id)
            .bind(sale)
            .bind(cost)
            .execute(&mut *tx)
            .await?;
            let same: bool = sqlx::query_scalar(
                "SELECT EXISTS(SELECT FROM personal_voucher_activations
                WHERE voucher_id=$1::text::uuid AND sale_ref=$2 AND channel_cost_micros=$3)",
            )
            .bind(id)
            .bind(sale)
            .bind(cost)
            .fetch_one(&mut *tx)
            .await?;
            if !same {
                return Err(Error::Conflict);
            }
            json!({"voucher_id":id,"activated":true})
        }
        _ => return Err(Error::Invalid),
    };
    tx.commit().await?;
    Ok(result)
}

pub fn router(identity: UserIdentity, standalone: bool) -> Router {
    let mut routes = Router::new().route("/api/v1/automation/test-checkout/redeem", post(redeem));
    if standalone {
        routes = routes.route("/api/v1/automation/test-checkout/catalog", get(catalog));
    }
    routes
        .layer(DefaultBodyLimit::max(2048))
        .with_state(identity)
}

async fn catalog(State(identity): State<UserIdentity>, h: HeaderMap) -> Result<Response, Error> {
    let mut g = checkout_access(&identity, &h).await?;
    let owner = g.view().personal_owner_id.clone();
    let paused: bool = sqlx::query_scalar(
        "SELECT EXISTS(SELECT FROM test_dispute_work WHERE owner_id=$1 AND blocks_spend)",
    )
    .bind(&owner)
    .fetch_one(&mut **g.transaction())
    .await?;
    let view = g.finish().await?;
    Ok(private(
        Json(
            json!({"test_mode":true,"merchant_id":"acct_orange_vouchers",
        "owner_id":owner,"user_id":view.user_id,"spending_paused":paused,"restricted_orders":[],
        "orders":[],"offers":[],"next_cursor":null}),
        )
        .into_response(),
    ))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Redemption {
    user_id: String,
    owner_id: String,
    code: String,
}

async fn redeem(
    State(identity): State<UserIdentity>,
    h: HeaderMap,
    body: Result<Json<Redemption>, axum::extract::rejection::JsonRejection>,
) -> Result<Response, Error> {
    let mut g = checkout_access(&identity, &h).await?;
    let Json(request) = body.map_err(|_| Error::Invalid)?;
    let owner = &request.owner_id;
    if g.view().user_id != request.user_id || g.view().personal_owner_id != *owner {
        return Err(Error::Forbidden);
    }
    let tx = g.transaction();
    sqlx::query("SET LOCAL lock_timeout='3s'")
        .execute(&mut **tx)
        .await?;
    // A second SELECT after locking sees a concurrent winner at READ COMMITTED.
    let card = sqlx::query(
        "SELECT v.voucher_id::text AS id,v.kind,v.usd_micros
        FROM personal_vouchers v JOIN personal_voucher_activations a USING(voucher_id)
        WHERE v.code_digest=$1 FOR UPDATE OF v",
    )
    .bind(digest(&request.code)?)
    .fetch_optional(&mut **tx)
    .await?
    .ok_or(Error::Invalid)?;
    let id: &str = card.try_get("id")?;
    let kind: &str = card.try_get("kind")?;
    let units: i64 = card.try_get("usd_micros")?;
    returns::require_live(tx, id).await?;
    let prior: Option<String> = sqlx::query_scalar(
        "SELECT owner_id FROM personal_voucher_redemptions WHERE voucher_id=$1::text::uuid",
    )
    .bind(id)
    .fetch_optional(&mut **tx)
    .await?;
    if let Some(previous) = prior {
        if previous != *owner {
            return Err(Error::Invalid);
        }
    } else {
        credit(tx, owner, id, kind, units).await?;
    }
    let view = g.finish().await?;
    Ok(private(
        Json(
            json!({"user_id":view.user_id,"owner_id":owner,"voucher_id":id,
        "unit":USD,"kind":kind,"usd_micros":units.to_string()}),
        )
        .into_response(),
    ))
}

async fn credit(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    owner: &str,
    id: &str,
    kind: &str,
    units: i64,
) -> Result<(), Error> {
    sqlx::query("SELECT generation FROM test_spend_policy_fences WHERE owner_id=$1 FOR SHARE")
        .bind(owner)
        .fetch_one(&mut **tx)
        .await?;
    if sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(SELECT FROM test_dispute_work WHERE owner_id=$1 AND blocks_spend)",
    )
    .bind(owner)
    .fetch_one(&mut **tx)
    .await?
    {
        return Err(Error::SpendingPaused);
    }
    let update = match kind {
        "gift" => {
            "UPDATE wallets SET gift=gift+$2 WHERE owner_id=$1 AND gift<=9223372036854775807-$2"
        }
        "purchased" => {
            "UPDATE wallets SET purchased=purchased+$2 WHERE owner_id=$1 AND purchased<=9223372036854775807-$2"
        }
        _ => return Err(Error::Mismatch),
    };
    if sqlx::query(update)
        .bind(owner)
        .bind(units)
        .execute(&mut **tx)
        .await?
        .rows_affected()
        != 1
    {
        return Err(Error::Conflict);
    }
    let key = format!("voucher:{id}");
    crate::store::ledger(
        tx,
        owner,
        &key,
        vec![
            (format!("{owner}:{kind}:available"), units),
            (format!("voucher:{kind}:clearing"), -units),
        ],
    )
    .await
    .map_err(|_| Error::Unavailable)?;
    sqlx::query("INSERT INTO personal_voucher_redemptions(voucher_id,owner_id,transaction_id)
        VALUES($1::text::uuid,$2,(SELECT transaction_id FROM ledger_transactions WHERE business_key=$3))")
        .bind(id).bind(owner).bind(&key).execute(&mut **tx).await?;
    if kind == "purchased" {
        sqlx::query(
            "INSERT INTO test_purchase_lots(order_id,owner_id,acquired_at,original_units,available)
            VALUES($1,$2,clock_timestamp(),$3,$3)",
        )
        .bind(key)
        .bind(owner)
        .bind(units)
        .execute(&mut **tx)
        .await?;
    }
    Ok(())
}
