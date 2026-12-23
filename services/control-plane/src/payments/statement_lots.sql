-- Compare current balances and their current sources in one MVCC snapshot.
-- This is distinct from the time-bounded totals on the merchant statement.
WITH touched AS (
    SELECT unnest($1::text[]) AS order_id
    UNION
    SELECT order_id FROM test_refund_orders WHERE refund_id = ANY($2::text[])
), allocations AS (
    SELECT a.order_id,
        sum(a.held) FILTER (WHERE a.charged IS NULL) AS held,
        sum(a.charged) AS spent
    FROM test_job_lot_allocations a JOIN touched USING(order_id)
    GROUP BY a.order_id
), refunds AS (
    SELECT r.order_id,
        sum(r.held_units) FILTER (WHERE c.refund_id IS NULL) AS held,
        sum(r.held_units) FILTER (WHERE c.outcome='succeeded') AS returned,
        bool_and(r.owner_id=f.owner_id AND r.currency=f.currency AND
            CASE WHEN c.refund_id IS NULL THEN r.state NOT IN ('succeeded','failed','cancelled')
                 ELSE c.outcome=r.state END) AS valid
    FROM test_refund_orders r JOIN touched USING(order_id)
    JOIN test_credit_fulfillments f USING(order_id)
    LEFT JOIN test_refund_receipts c USING(refund_id)
    GROUP BY r.order_id
)
SELECT f.order_id, f.owner_id,
       coalesce(u.spent,0)::text AS spent, coalesce(u.held,0)::text AS job_held,
       coalesce(r.returned,0)::text AS refunded, coalesce(r.held,0)::text AS refund_held
FROM touched JOIN test_credit_fulfillments f USING(order_id)
JOIN test_checkout_orders o USING(order_id)
LEFT JOIN test_purchase_lots l USING(order_id)
LEFT JOIN allocations u USING(order_id)
LEFT JOIN refunds r USING(order_id)
WHERE o.merchant_id=$3 AND (
    l.order_id IS NULL OR f.owner_id<>l.owner_id OR f.microcredits<>l.original_units
    OR l.spent<>coalesce(u.spent,0) OR l.job_held<>coalesce(u.held,0)
    OR l.refunded<>coalesce(r.returned,0) OR l.refund_held<>coalesce(r.held,0)
    OR r.valid IS FALSE
)
ORDER BY f.order_id
