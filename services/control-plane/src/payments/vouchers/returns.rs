//! Offline settlement of unused, paid sandbox card balances. Both the sale
//! and the original intent must match when the second operator records a result.
use super::*;
use serde_json::Value;
use sqlx::{Postgres, Transaction};

type Tx<'a> = Transaction<'a, Postgres>;

pub(super) async fn lock_card(tx: &mut Tx<'_>, id: &str) -> Result<(), Error> {
    sqlx::query("SELECT FROM personal_vouchers WHERE voucher_id=$1::text::uuid FOR UPDATE")
        .bind(id)
        .fetch_optional(&mut **tx)
        .await?
        .ok_or(Error::Invalid)?;
    Ok(())
}

// Check after taking the row lock. A blocked SELECT may have a snapshot
// predating a concurrent void or redemption.
pub(super) async fn require_live(tx: &mut Tx<'_>, id: &str) -> Result<(), Error> {
    if sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(SELECT FROM personal_voucher_voids WHERE voucher_id=$1::text::uuid)",
    )
    .bind(id)
    .fetch_one(&mut **tx)
    .await?
    {
        return Err(Error::Invalid);
    }
    Ok(())
}

pub(super) async fn void_card(tx: &mut Tx<'_>, id: &str) -> Result<Value, Error> {
    lock_card(tx, id).await?;
    if sqlx::query_scalar::<_, bool>(
        "SELECT EXISTS(SELECT FROM personal_voucher_redemptions WHERE voucher_id=$1::text::uuid)",
    )
    .bind(id)
    .fetch_one(&mut **tx)
    .await?
    {
        return Err(Error::Conflict);
    }
    sqlx::query("INSERT INTO personal_voucher_voids(voucher_id) VALUES ($1::text::uuid) ON CONFLICT DO NOTHING")
        .bind(id).execute(&mut **tx).await?;
    Ok(json!({"voucher_id":id,"state":"void"}))
}

pub(super) async fn inspect(tx: &mut Tx<'_>, sale: &str) -> Result<Value, Error> {
    sqlx::query_scalar("SELECT jsonb_build_object(
        'kind',v.kind,'unit','usd-micro-v1','face_micros',v.usd_micros::text,
        'channel_cost_micros',a.channel_cost_micros::text,
        'state',CASE WHEN x.voucher_id IS NOT NULL THEN 'void'
                     WHEN r.voucher_id IS NULL THEN 'active' ELSE 'redeemed' END,
        'available_micros',coalesce(l.available,0)::text,
        'refundable_cents',CASE WHEN coalesce(l.refund_held,0)>0 THEN '0' ELSE (coalesce(l.available,0)/10000)::text END,
        'job_held_micros',coalesce(l.job_held,0)::text,
        'refund_held_micros',coalesce(l.refund_held,0)::text,
        'refunded_micros',coalesce(l.refunded,0)::text,
        'spent_micros',coalesce(l.spent,0)::text,
        'last_request',last.request_id,'outcome',last.outcome)
        FROM personal_voucher_activations a JOIN personal_vouchers v USING(voucher_id)
        LEFT JOIN personal_voucher_voids x USING(voucher_id)
        LEFT JOIN personal_voucher_redemptions r USING(voucher_id)
        LEFT JOIN test_purchase_lots l ON l.order_id=r.lot_id AND l.owner_id=r.owner_id
        LEFT JOIN LATERAL (SELECT h.request_id,coalesce(f.outcome,'held') AS outcome
             FROM personal_voucher_returns h LEFT JOIN personal_voucher_return_receipts f USING(request_id)
             WHERE h.voucher_id=v.voucher_id ORDER BY h.requested_at DESC,h.request_id DESC LIMIT 1) last ON true
        WHERE a.sale_ref=$1")
        .bind(sale).fetch_optional(&mut **tx).await?.ok_or(Error::NotFound)
}

pub(super) async fn process(
    tx: &mut Tx<'_>,
    sale: &str,
    request: &str,
    cents: &str,
    decision: Option<(&str, &str)>,
) -> Result<Value, Error> {
    if !valid_order(request) {
        return Err(Error::Invalid);
    }
    let amount = cents
        .parse::<i64>()
        .ok()
        .filter(|n| (1..=10_000).contains(n) && n.to_string() == cents)
        .ok_or(Error::Invalid)?;
    let units = amount * 10_000;
    // Serialize all replays of this operation, including accidental reuse
    // against another sale. Wallet then lot is the allocation writer's order.
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1,152))")
        .bind(request)
        .execute(&mut **tx)
        .await?;
    let (id, owner, lot): (String, String, String) = sqlx::query_as(
        "SELECT v.voucher_id::text,r.owner_id,r.lot_id FROM personal_vouchers v
         JOIN personal_voucher_activations a USING(voucher_id)
         JOIN personal_voucher_redemptions r USING(voucher_id)
         JOIN wallets w ON w.owner_id=r.owner_id
         WHERE a.sale_ref=$1 AND v.kind='purchased' FOR UPDATE OF w",
    )
    .bind(sale)
    .fetch_optional(&mut **tx)
    .await?
    .ok_or(Error::NotFound)?;
    let prior = sqlx::query(
        "SELECT h.voucher_id::text AS card,h.usd_cents,h.maker=session_user AS own,
                f.outcome,f.reference FROM personal_voucher_returns h
         LEFT JOIN personal_voucher_return_receipts f USING(request_id)
         WHERE h.request_id=$1::text::uuid",
    )
    .bind(request)
    .fetch_optional(&mut **tx)
    .await?;
    let state = if let Some(row) = prior {
        if row.try_get::<&str, _>("card")? != id || row.try_get::<i64, _>("usd_cents")? != amount {
            return Err(Error::Conflict);
        }
        if let Some(result) = row.try_get::<Option<&str>, _>("outcome")? {
            if let Some((status, reference)) = decision
                && (status != result || reference != row.try_get::<&str, _>("reference")?)
            {
                return Err(Error::Conflict);
            }
            result.to_owned()
        } else if let Some((status, reference)) = decision {
            if row.try_get::<bool, _>("own")? {
                return Err(Error::Forbidden);
            }
            if !matches!(status, "failed" | "succeeded") {
                return Err(Error::Invalid);
            }
            finish(tx, &owner, &lot, request, units, status, reference).await?;
            status.to_owned()
        } else {
            "held".to_owned()
        }
    } else {
        if decision.is_some() {
            return Err(Error::NotFound);
        }
        let changed = sqlx::query(
            "UPDATE test_purchase_lots SET available=available-$3,refund_held=$3
             WHERE order_id=$1 AND owner_id=$2 AND available>=$3 AND refund_held=0",
        )
        .bind(&lot)
        .bind(&owner)
        .bind(units)
        .execute(&mut **tx)
        .await?;
        if changed.rows_affected() != 1 {
            return Err(Error::Conflict);
        }
        let locked = sqlx::query(
            "UPDATE wallets SET purchased=purchased-$2,reserved_purchased=reserved_purchased+$2
            WHERE owner_id=$1 AND purchased>=$2",
        )
        .bind(&owner)
        .bind(units)
        .execute(&mut **tx)
        .await?;
        if locked.rows_affected() != 1 {
            return Err(Error::Mismatch);
        }
        let key = format!("voucher-hold:{request}");
        crate::store::ledger(
            tx,
            &owner,
            &key,
            vec![
                (format!("{owner}:purchased:available"), -units),
                (format!("{owner}:purchased:refund-held"), units),
            ],
        )
        .await
        .map_err(|_| Error::Unavailable)?;
        sqlx::query("INSERT INTO personal_voucher_returns(request_id,voucher_id,usd_cents,hold_transaction)
            VALUES ($1::text::uuid,$2::text::uuid,$3,(SELECT transaction_id FROM ledger_transactions WHERE business_key=$4))")
            .bind(request).bind(&id).bind(amount).bind(key).execute(&mut **tx).await?;
        "held".to_owned()
    };
    Ok(json!({"request_id":request, "usd_cents":cents,"state":state}))
}

async fn finish(
    tx: &mut Tx<'_>,
    owner: &str,
    lot: &str,
    request: &str,
    units: i64,
    status: &str,
    reference: &str,
) -> Result<(), Error> {
    let released = if status == "failed" { units } else { 0 };
    let changed=sqlx::query("UPDATE test_purchase_lots SET refund_held=0,available=available+$4,refunded=refunded+($3-$4)
        WHERE order_id=$1 AND owner_id=$2 AND refund_held=$3")
        .bind(lot).bind(owner).bind(units).bind(released).execute(&mut **tx).await?;
    if changed.rows_affected() != 1 {
        return Err(Error::Mismatch);
    }
    let wallet = sqlx::query(
        "UPDATE wallets SET reserved_purchased=reserved_purchased-$2,purchased=purchased+$3
        WHERE owner_id=$1 AND reserved_purchased>=$2",
    )
    .bind(owner)
    .bind(units)
    .bind(released)
    .execute(&mut **tx)
    .await?;
    if wallet.rows_affected() != 1 {
        return Err(Error::Mismatch);
    }
    let destination = if released > 0 {
        format!("{owner}:purchased:available")
    } else {
        "voucher:purchased:clearing".to_owned()
    };
    let key = format!("voucher-end:{request}");
    crate::store::ledger(
        tx,
        owner,
        &key,
        vec![
            (format!("{owner}:purchased:refund-held"), -units),
            (destination, units),
        ],
    )
    .await
    .map_err(|_| Error::Unavailable)?;
    sqlx::query("INSERT INTO personal_voucher_return_receipts(request_id,outcome,reference,final_transaction)
        VALUES ($1::text::uuid,$2,$3,(SELECT transaction_id FROM ledger_transactions WHERE business_key=$4))")
        .bind(request).bind(status).bind(reference).bind(key).execute(&mut **tx).await?;
    Ok(())
}
