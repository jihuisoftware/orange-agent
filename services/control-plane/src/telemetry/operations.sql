WITH holds AS (
    SELECT t.created_at
    FROM jobs j JOIN ledger_transactions t ON t.owner_id=j.owner_id AND t.business_key='reserve:'||j.job_id
    WHERE j.reserved>0 AND j.settlement_state='pending'
)
SELECT (SELECT count(*) FROM jobs WHERE execution_state='queued') AS queued_jobs,
       (SELECT count(*) FROM worker_execution_attempts WHERE state IN ('offered','started') AND lease_expires_at<=statement_timestamp()) AS expired_attempts,
       (SELECT count(*) FROM worker_execution_attempts WHERE state='unknown') AS unknown_attempts,
       (SELECT count(*) FROM holds) AS pending_holds,
       (SELECT floor(extract(epoch FROM statement_timestamp()-min(created_at)))::bigint FROM holds) AS oldest_hold_seconds,
       (SELECT count(*) FROM outbox WHERE delivered_at IS NULL) AS outbox_pending,
       (SELECT floor(extract(epoch FROM statement_timestamp()-min(created_at)))::bigint FROM outbox WHERE delivered_at IS NULL) AS oldest_outbox_seconds,
       (SELECT count(*) FROM test_stripe_work WHERE result IS NULL AND next_attempt<=statement_timestamp()) AS due_checkout_events,
       (SELECT count(*) FROM reconciliation_cases WHERE environment='dev' AND state<>'resolved') AS unresolved_cases
