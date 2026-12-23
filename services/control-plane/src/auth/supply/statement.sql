WITH instant AS MATERIALIZED (SELECT provider_credit_now() AS now),
anchor AS MATERIALIZED (
    SELECT recorded_at,reference FROM personal_supply_entries
    WHERE owner_id=$1 AND user_id=$2 AND ($3='all' OR category=$3) AND reference=$4::text::uuid
), page AS MATERIALIZED (
    SELECT i.* FROM personal_supply_entries i WHERE i.owner_id=$1 AND i.user_id=$2
    AND ($3='all' OR i.category=$3)
    AND ($4::text IS NULL OR (i.recorded_at,i.reference)<(SELECT recorded_at,reference FROM anchor))
    ORDER BY i.recorded_at DESC,i.reference DESC LIMIT 17
)
SELECT w.earned::text AS available, w.pending_earned::text AS pending,w.reserved_earned::text AS reserved,
    ($4::text IS NULL OR EXISTS(SELECT FROM anchor)) AS valid_cursor,
    i.reference::text AS reference,i.category,i.modality,
    floor(extract(epoch FROM i.recorded_at))::bigint AS recorded,
    e.units, floor(extract(epoch FROM e.eligible_at))::bigint AS eligible,
    floor(extract(epoch FROM r.released_at))::bigint AS released,
    CASE
    WHEN j.settlement_state='reversed' THEN 'reversed'
    WHEN i.category='unsuccessful' AND j.execution_state IN ('failed','cancelled')
        AND j.settlement_state='settled' AND j.charge=0 AND s.job_id IS NULL
        AND cr.job_id IS NOT NULL AND cr.released=j.reserved
        AND NOT EXISTS(SELECT FROM job_response_commits c WHERE c.job_id=i.job_id) THEN j.execution_state
    WHEN i.category='delivered' AND j.execution_state='succeeded' AND j.settlement_state='settled'
         AND s.charge=j.charge AND s.provider_owner_id=$1 AND m.state='posted'
         AND m.transaction_id=s.transaction_id AND cr.job_id IS NULL THEN
        CASE WHEN s.provider_pending=0 AND e.job_id IS NULL THEN 'zero'
             WHEN e.source_transaction=s.transaction_id AND e.provider_owner=$1 AND e.units=s.provider_pending
                  AND EXISTS(SELECT FROM ledger_entries l WHERE l.transaction_id=s.transaction_id
                      AND l.account=$1||':earned:pending' AND l.amount=e.units) THEN
               CASE WHEN r.job_id IS NOT NULL THEN
                      CASE WHEN EXISTS(SELECT FROM ledger_entries l WHERE l.transaction_id=r.transaction_id
                              AND l.account=$1||':earned:available' AND l.amount=e.units)
                           AND EXISTS(SELECT FROM ledger_entries l WHERE l.transaction_id=r.transaction_id
                              AND l.account=$1||':earned:pending' AND l.amount=-e.units)
                           THEN 'available' ELSE 'unconfirmed' END
                    WHEN EXISTS (SELECT FROM test_job_lot_allocations a
                        JOIN test_dispute_work d USING(order_id)
                        WHERE a.job_id=i.job_id AND a.charged>0 AND d.blocks_spend)
                        THEN 'on_hold'
                    WHEN e.eligible_at<=t.now THEN 'review' ELSE 'pending' END
             ELSE 'unconfirmed' END
    ELSE 'unconfirmed' END AS state
FROM wallets w CROSS JOIN instant t LEFT JOIN page i ON true
LEFT JOIN jobs j ON j.job_id=i.job_id
LEFT JOIN job_settlements s ON s.job_id=i.job_id
LEFT JOIN job_cleanup_releases cr ON cr.job_id=i.job_id
LEFT JOIN metering_receipts m ON m.job_id=i.job_id
LEFT JOIN provider_earning_origins e ON e.job_id=i.job_id
LEFT JOIN provider_earning_releases r ON r.job_id=i.job_id
WHERE w.owner_id=$1 ORDER BY i.recorded_at DESC,i.reference DESC
