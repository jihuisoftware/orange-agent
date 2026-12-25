-- One MVCC snapshot. No card secret, sale reference, user ID or task text.
WITH allocations AS (
    SELECT a.order_id,
           sum(a.held) FILTER (WHERE a.charged IS NULL) AS held,
           sum(a.charged) AS spent,
           bool_and(j.owner_id=l.owner_id AND (a.charged IS NULL OR a.charged=0 OR
             (s.job_id IS NOT NULL AND s.charge>=a.charged AND s.platform_fee=div(s.charge::numeric*(SELECT market_fee_bps FROM personal_usd_sandbox),10000)
              AND s.charge=s.provider_pending+s.platform_fee))) IS TRUE AS valid
    FROM test_job_lot_allocations a JOIN test_purchase_lots l USING(order_id)
    JOIN jobs j USING(job_id) LEFT JOIN job_settlements s USING(job_id)
    WHERE l.voucher_origin IS NOT NULL GROUP BY a.order_id
), returns AS (
    SELECT h.voucher_id,
           sum(h.usd_cents*10000) FILTER (WHERE f.request_id IS NULL) AS held,
           sum(h.usd_cents*10000) FILTER (WHERE f.outcome='succeeded') AS refunded,
           bool_and(t.owner_id=r.owner_id AND t.business_key='voucher-hold:'||h.request_id::text
               AND EXISTS(SELECT FROM ledger_entries WHERE transaction_id=h.hold_transaction
                   AND account=r.owner_id||':purchased:refund-held' AND amount=h.usd_cents*10000)
               AND EXISTS(SELECT FROM ledger_entries WHERE transaction_id=h.hold_transaction
                   AND account=r.owner_id||':purchased:available' AND amount=-h.usd_cents*10000)
               AND (f.request_id IS NULL OR (h.maker<>f.checker AND e.owner_id=r.owner_id
                   AND e.business_key='voucher-end:'||h.request_id::text
                   AND EXISTS(SELECT FROM ledger_entries WHERE transaction_id=f.final_transaction
                     AND account=r.owner_id||':purchased:refund-held' AND amount=-h.usd_cents*10000)
                   AND EXISTS(SELECT FROM ledger_entries WHERE transaction_id=f.final_transaction
                     AND account=CASE WHEN f.outcome='failed' THEN r.owner_id||':purchased:available'
                            ELSE 'voucher:purchased:clearing' END AND amount=h.usd_cents*10000)))) AS valid
    FROM personal_voucher_returns h JOIN personal_voucher_redemptions r USING(voucher_id)
    LEFT JOIN personal_voucher_return_receipts f USING(request_id)
    JOIN ledger_transactions t ON t.transaction_id=h.hold_transaction
    LEFT JOIN ledger_transactions e ON e.transaction_id=f.final_transaction
    GROUP BY h.voucher_id
), cards AS (
    SELECT v.kind, v.usd_micros, a.channel_cost_micros, x.voucher_id IS NOT NULL AS void,
           r.voucher_id IS NOT NULL AS redeemed, l.available, l.spent, l.job_held, l.refund_held, l.refunded,
           CASE WHEN r.voucher_id IS NULL THEN true ELSE
             x.voucher_id IS NULL AND t.owner_id=r.owner_id AND t.business_key=r.lot_id
             AND EXISTS(SELECT FROM ledger_entries WHERE transaction_id=r.transaction_id
                 AND account=r.owner_id||':'||v.kind||':available' AND amount=v.usd_micros)
             AND EXISTS(SELECT FROM ledger_entries WHERE transaction_id=r.transaction_id
                 AND account='voucher:'||v.kind||':clearing' AND amount=-v.usd_micros)
             AND CASE WHEN v.kind='gift' THEN l.order_id IS NULL AND h.voucher_id IS NULL ELSE
               l.owner_id=r.owner_id AND l.original_units=v.usd_micros
               AND l.job_held=coalesce(j.held,0) AND l.spent=coalesce(j.spent,0)
               AND l.refund_held=coalesce(h.held,0) AND l.refunded=coalesce(h.refunded,0)
               AND coalesce(j.valid,true) AND coalesce(h.valid,true)
             END
           END AS valid
    FROM personal_vouchers v LEFT JOIN personal_voucher_activations a USING(voucher_id)
    LEFT JOIN personal_voucher_voids x USING(voucher_id)
    LEFT JOIN personal_voucher_redemptions r USING(voucher_id)
    LEFT JOIN ledger_transactions t ON t.transaction_id=r.transaction_id
    LEFT JOIN test_purchase_lots l ON l.order_id=r.lot_id
    LEFT JOIN allocations j ON j.order_id=r.lot_id
    LEFT JOIN returns h ON h.voucher_id=v.voucher_id
    WHERE v.batch=$1
)
SELECT jsonb_build_object(
    'batch',$1::text,'unit','usd-micro-v1','issued',count(*),
    'market_fee_bps',(SELECT market_fee_bps FROM personal_usd_sandbox),
    'void',count(*) FILTER(WHERE void),'activated',count(channel_cost_micros),
    'redeemed',count(*) FILTER(WHERE redeemed),
    'channel_cost',coalesce(sum(channel_cost_micros),0)::text,
    'gift_credited',coalesce(sum(usd_micros) FILTER(WHERE redeemed AND kind='gift'),0)::text,
    'purchased_credited',coalesce(sum(usd_micros) FILTER(WHERE redeemed AND kind='purchased'),0)::text,
    'available',coalesce(sum(available),0)::text,'spent',coalesce(sum(spent),0)::text,
    'job_held',coalesce(sum(job_held),0)::text,'refund_held',coalesce(sum(refund_held),0)::text,
    'refunded',coalesce(sum(refunded),0)::text,'mismatches',count(*) FILTER(WHERE valid IS NOT TRUE)
) FROM cards HAVING count(*)>0
