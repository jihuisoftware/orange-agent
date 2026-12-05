-- Compare unsettled holds, issued quotes and original posting groups in one recovery snapshot.
WITH pending AS (
    SELECT job_id,owner_id,root_budget_id,invocation_id,quote_id,request_digest,reserved,
           held_gift,held_earned,held_purchased
      FROM jobs WHERE settlement_state='pending'
), totals AS (
    SELECT root_budget_id,sum(reserved::numeric) AS held FROM pending GROUP BY root_budget_id
), reserves AS (
    SELECT p.job_id,t.transaction_id
      FROM pending p JOIN ledger_transactions t ON t.owner_id=p.owner_id AND t.business_key='reserve:'||p.job_id
), expected AS (
    SELECT p.job_id,p.owner_id||':'||v.bucket||':'||side.label AS account, v.amount::numeric*side.sign AS amount
      FROM pending p
     CROSS JOIN LATERAL (VALUES ('gift',p.held_gift),('earned',p.held_earned),('purchased',p.held_purchased)) v(bucket,amount)
     CROSS JOIN (VALUES ('available',-1),('reserved',1)) side(label,sign)
), posted AS (
    SELECT r.job_id,e.account,e.amount FROM reserves r JOIN ledger_entries e USING(transaction_id)
), bad_postings AS (
    SELECT coalesce(e.job_id,a.job_id) AS job_id
      FROM expected e FULL JOIN posted a USING(job_id,account)
     WHERE e.job_id IS NULL OR e.amount<>coalesce(a.amount,0)
), submit_keys AS (
    SELECT p.job_id,count(i.resource_id) AS keys,
           bool_or(i.owner_id<>p.owner_id OR i.digest<>p.request_digest) AS wrong
      FROM pending p LEFT JOIN idempotency i ON i.resource_id=p.job_id AND i.operation='submit_job'
     GROUP BY p.job_id
)
SELECT json_build_object(
    'observed_pending_jobs',(SELECT count(*) FROM pending),
    'budget_hold_mismatches',(SELECT count(*) FROM budget_roots b LEFT JOIN totals t USING(root_budget_id)
                               WHERE b.reserved::numeric<>coalesce(t.held,0)),
    'quote_or_owner_mismatches',(SELECT count(*) FROM pending p LEFT JOIN quotes q USING(quote_id)
                                LEFT JOIN budget_roots b ON b.root_budget_id=p.root_budget_id
                                WHERE q.owner_id IS DISTINCT FROM p.owner_id OR b.owner_id IS DISTINCT FROM p.owner_id
                                   OR q.root_budget_id IS DISTINCT FROM p.root_budget_id
                                   OR q.invocation_id IS DISTINCT FROM p.invocation_id OR q.max_amount IS DISTINCT FROM p.reserved),
    'submission_receipt_mismatches',(SELECT count(*) FROM submit_keys WHERE keys=0 OR wrong),
    'missing_reservations',(SELECT count(*) FROM pending p LEFT JOIN reserves r USING(job_id) WHERE r.transaction_id IS NULL),
    'reservation_posting_mismatches',(SELECT count(DISTINCT job_id) FROM bad_postings),
    'premature_terminal_postings',(SELECT count(*) FROM pending p WHERE EXISTS (
        SELECT FROM ledger_transactions t WHERE t.owner_id=p.owner_id AND t.business_key IN ('settle:'||p.job_id,'release:'||p.job_id)
    ))
);
