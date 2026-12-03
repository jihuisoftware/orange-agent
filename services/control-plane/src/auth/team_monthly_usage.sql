WITH selected AS (
    SELECT coalesce($2::text,to_char(statement_timestamp() AT TIME ZONE 'UTC','YYYY-MM')) AS period
), bounds AS (
    SELECT period,(period||'-01')::date AS first_day FROM selected
), facts AS (
    SELECT j.job_id,j.settlement_state,j.charge,j.reserved,s.charge AS original_charge,
        t.owner_id AS posted_owner,t.business_key AS posted_key
    FROM bounds b JOIN ledger_transactions l ON l.owner_id=$1 AND l.business_key LIKE 'reserve:%'
        AND l.created_at >= (b.first_day::timestamp AT TIME ZONE 'UTC')
        AND l.created_at < ((b.first_day + interval '1 month') AT TIME ZONE 'UTC')
    LEFT JOIN jobs j ON j.job_id=substr(l.business_key,9) AND j.owner_id=l.owner_id
    LEFT JOIN job_settlements s ON s.job_id=j.job_id
    LEFT JOIN ledger_transactions t ON t.transaction_id=s.transaction_id
)
SELECT (SELECT period FROM selected) AS period,
    (count(*) FILTER(WHERE settlement_state='pending'))::text AS pending_jobs,
    (count(*) FILTER(WHERE settlement_state IN ('settled','reversed')))::text AS closed_jobs,
    coalesce(sum(reserved) FILTER(WHERE settlement_state='pending'),0)::text AS reserved_microcredits,
    coalesce(sum(coalesce(original_charge,charge)) FILTER(WHERE settlement_state IN ('settled','reversed')),0)::text AS spent_microcredits,
    count(*) FILTER(WHERE job_id IS NULL OR (settlement_state<>'pending' AND original_charge IS NULL AND charge IS DISTINCT FROM 0)
        OR (original_charge IS NOT NULL AND (settlement_state='pending' OR posted_owner IS DISTINCT FROM $1
            OR posted_key IS DISTINCT FROM ('settle:'||job_id) OR (settlement_state='settled' AND charge IS DISTINCT FROM original_charge)))) AS missing_facts
FROM facts
