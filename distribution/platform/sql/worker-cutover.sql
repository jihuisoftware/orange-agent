-- Run only on a fenced source/successor before admitting new Worker connections.
-- Lease expiry bounds authority. It never demonstrates that execution stopped.
WITH events AS (
    SELECT attempt_id, bool_or(kind = 'cpu.cleanup_confirmed') AS cleaned,
           bool_or(kind = 'assignment.rejected') AS rejected, bool_or(kind = 'start.granted') AS started
      FROM worker_execution_events
     WHERE kind IN ('cpu.cleanup_confirmed','assignment.rejected','start.granted')
     GROUP BY attempt_id
)
SELECT json_build_object(
    'live_sessions', (SELECT count(*) FROM worker_sessions WHERE expires_at > transaction_timestamp()),
    'offered_attempts', count(*) FILTER (WHERE a.state = 'offered'),
    'started_attempts', count(*) FILTER (WHERE a.state = 'started'),
    'unknown_attempts', count(*) FILTER (WHERE a.state = 'unknown'),
    'unrecognized_attempts', count(*) FILTER (WHERE a.state NOT IN ('offered','started','unknown','closed','rejected')),
    'unconfirmed_closures', count(*) FILTER (WHERE a.state = 'closed' AND (
        r.attempt_id IS NULL OR e.cleaned IS NOT TRUE OR e.rejected IS TRUE OR e.started IS NOT TRUE)),
    'unconfirmed_rejections', count(*) FILTER (WHERE a.state = 'rejected' AND (
        a.ack_digest IS NULL OR a.execution_journal_id IS NOT NULL OR a.broker_grant_id IS NOT NULL
        OR a.broker_epoch IS NOT NULL OR a.slot_generation IS NOT NULL OR a.start_budget_ms IS NOT NULL
        OR e.rejected IS NOT TRUE OR e.started IS TRUE OR e.cleaned IS TRUE OR r.attempt_id IS NOT NULL)),
    'unexpired_input_download_grants', (SELECT count(*) FROM worker_input_download_grants
        WHERE expires_unix > floor(extract(epoch FROM transaction_timestamp()))::bigint)
)
FROM worker_execution_attempts a
LEFT JOIN events e ON e.attempt_id = a.attempt_id
LEFT JOIN worker_cpu_cleanup_receipts r ON (r.attempt_id,r.job_id,r.node_id) = (a.attempt_id,a.job_id,a.node_id);
