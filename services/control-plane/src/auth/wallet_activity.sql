-- One page plus lookahead. The opaque cursor belongs to this user, owner and
-- (when selected) the refund subset. Equal timestamps are broken by UUID.
WITH anchor AS (
    SELECT a.recorded_at,a.reference
      FROM personal_wallet_activity a
     WHERE a.owner_id=$1 AND a.user_id=$2 AND a.reference=$3::text::uuid
       AND (NOT $4 OR EXISTS(SELECT FROM ledger_entries e WHERE e.transaction_id=a.transaction_id
                   AND e.account=$1||':purchased:refund-held' AND e.amount<>0))
), page AS MATERIALIZED (
    SELECT a.* FROM personal_wallet_activity a
     WHERE a.owner_id=$1 AND a.user_id=$2
       AND ($3::text IS NULL OR (a.recorded_at,a.reference)<(SELECT recorded_at,reference FROM anchor))
       AND (NOT $4 OR EXISTS(SELECT FROM ledger_entries e WHERE e.transaction_id=a.transaction_id
                   AND e.account=$1||':purchased:refund-held' AND e.amount<>0))
     ORDER BY a.recorded_at DESC,a.reference DESC LIMIT 17
)
SELECT ($3::text IS NULL OR EXISTS(SELECT FROM anchor)) AS valid_cursor,
       p.reference::text AS reference, floor(extract(epoch FROM p.recorded_at))::bigint AS recorded_unix,
       CASE
         WHEN origin.provider_owner=$1 THEN 'income_pending'
         WHEN rel.transaction_id IS NOT NULL THEN 'income_release'
         WHEN starts_with(t.business_key,'voucher:') AND t.owner_id=$1 THEN 'voucher'
         WHEN vh.request_id IS NOT NULL AND t.transaction_id=vh.hold_transaction THEN 'refund_hold'
         WHEN vh.request_id IS NOT NULL THEN 'refund_end'
         WHEN paid.order_id IS NOT NULL THEN 'purchase'
         WHEN refund.refund_id IS NOT NULL AND t.business_key='test-refund-hold:'||refund.refund_id THEN 'refund_hold'
         WHEN refund.refund_id IS NOT NULL THEN 'refund_end'
         WHEN t.owner_id=$1 AND t.business_key LIKE 'reserve:%' THEN 'reservation'
         WHEN t.owner_id=$1 AND t.business_key LIKE 'release:%' THEN 'release'
         WHEN t.owner_id=$1 AND t.business_key LIKE 'settle:%' THEN 'settlement'
         ELSE 'adjustment'
       END AS kind,
       link.reference::text AS related_reference,
       COALESCE(paid.order_id, refund.order_id, vh.voucher_id::text) AS order_id,
       coalesce(refund.refund_id,vh.request_id::text) AS refund_id,
       coalesce(refund.amount_minor,vh.usd_cents) AS amount_minor,
       CASE WHEN vh.request_id IS NOT NULL THEN 'usd' ELSE refund.currency END AS currency,
       coalesce(refund.held_units,vh.usd_cents*10000) AS held_units,
       CASE WHEN vh.request_id IS NOT NULL THEN coalesce(vh.outcome,'held')
            WHEN refund.state IN ('succeeded','failed','cancelled') AND
             (rc.outcome IS DISTINCT FROM refund.state OR rtx.business_key IS DISTINCT FROM 'test-refund-end:'||refund.refund_id
              OR rtx.owner_id IS DISTINCT FROM $1 OR NOT EXISTS (
                  SELECT FROM ledger_entries re WHERE re.transaction_id=rc.transaction_id
                  AND re.account=$1||':purchased:refund-held' AND re.amount=-refund.held_units))
            THEN 'review_required' ELSE refund.state END AS refund_state,
       changes.buckets,changes.amounts
  FROM (SELECT 1) marker LEFT JOIN page p ON true
  LEFT JOIN ledger_transactions t ON t.transaction_id=p.transaction_id
  LEFT JOIN provider_earning_origins origin ON origin.source_transaction=t.transaction_id AND origin.provider_owner=$1
  LEFT JOIN provider_earning_releases rel ON rel.transaction_id=t.transaction_id AND t.owner_id=$1
  LEFT JOIN provider_earning_origins released ON released.job_id=rel.job_id AND released.provider_owner=$1
  LEFT JOIN test_credit_fulfillments paid ON paid.transaction_id=t.transaction_id AND paid.owner_id=$1 AND t.owner_id=$1
       AND EXISTS(SELECT FROM test_checkout_orders o WHERE o.order_id=paid.order_id AND o.requester_id=$2 AND o.owner_id=$1)
  LEFT JOIN LATERAL (
      SELECT h.request_id,h.voucher_id,h.usd_cents,h.hold_transaction,f.outcome,v.transaction_id
      FROM personal_voucher_returns h JOIN personal_voucher_redemptions v USING(voucher_id)
      LEFT JOIN personal_voucher_return_receipts f USING(request_id)
      WHERE v.owner_id=$1 AND t.owner_id=$1
        AND (h.hold_transaction=p.transaction_id OR f.final_transaction=p.transaction_id)
  ) vh ON true
  LEFT JOIN test_refund_orders refund ON refund.refund_id=CASE
         WHEN starts_with(t.business_key,'test-refund-hold:') THEN substr(t.business_key,18)
         WHEN starts_with(t.business_key,'test-refund-end:') THEN substr(t.business_key,17) END
       AND refund.owner_id=$1 AND refund.requester_id=$2 AND t.owner_id=$1 AND EXISTS(
         SELECT FROM test_checkout_orders o JOIN test_credit_fulfillments f USING(order_id)
          WHERE o.order_id=refund.order_id AND o.requester_id=$2 AND o.owner_id=$1 AND f.owner_id=$1
            AND f.currency=refund.currency)
  LEFT JOIN test_refund_receipts rc ON rc.refund_id=refund.refund_id
  LEFT JOIN ledger_transactions rtx ON rtx.transaction_id=rc.transaction_id
  LEFT JOIN test_credit_fulfillments purchase ON purchase.order_id=refund.order_id AND purchase.owner_id=$1
  LEFT JOIN ledger_transactions hold ON t.owner_id=$1 AND hold.owner_id=$1 AND hold.business_key=CASE
        WHEN starts_with(t.business_key,'settle:') THEN 'reserve:'||substr(t.business_key,8)
        WHEN starts_with(t.business_key,'release:') THEN 'reserve:'||substr(t.business_key,9) END
  LEFT JOIN personal_wallet_activity link ON link.owner_id=$1 AND link.user_id=$2 AND
       link.transaction_id=coalesce(purchase.transaction_id, vh.transaction_id, released.source_transaction, hold.transaction_id)
  LEFT JOIN LATERAL (
      SELECT array_agg(substr(e.account,length($1)+2) ORDER BY e.account) AS buckets,
             array_agg(e.amount ORDER BY e.account) AS amounts
        FROM ledger_entries e WHERE e.transaction_id=p.transaction_id AND e.amount<>0
          AND public.wallet_entry_owner(e.account)=$1
  ) changes ON true
 ORDER BY p.recorded_at DESC,p.reference DESC
