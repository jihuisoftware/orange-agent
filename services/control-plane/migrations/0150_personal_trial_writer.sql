-- Logical restores of personal trials start offline. The local database and
-- relation identities change on pg_restore even when the name is reused.
-- This is a single-cluster development fence, not physical replica election.
CREATE TABLE public.personal_trial_writer (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    generation uuid NOT NULL DEFAULT gen_random_uuid(),
    bound_name text NOT NULL,
    bound_db bigint NOT NULL,
    bound_table bigint NOT NULL,
    previous_name text,
    previous_db bigint,
    successor_name text,
    successor_db bigint,
    seal uuid,
    CHECK ((successor_name IS NULL) = (successor_db IS NULL)
       AND (successor_name IS NULL) = (seal IS NULL)),
    CHECK (successor_db <> bound_db)
);

CREATE FUNCTION public.initialize_personal_writer() RETURNS trigger
    LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO public.personal_trial_writer(bound_name,bound_db,bound_table)
      SELECT datname,oid,'public.personal_trial_writer'::regclass::oid
      FROM pg_database WHERE datname=current_database();
    RETURN NEW;
END $$;
CREATE TRIGGER personal_writer_activation AFTER INSERT ON public.personal_trial
    FOR EACH ROW EXECUTE FUNCTION public.initialize_personal_writer();

-- Never bind an existing pre-fence trial during a migration: it could be a
-- stale backup. Such databases require a separate offline authority check.
CREATE FUNCTION public.personal_writer_current() RETURNS boolean
    LANGUAGE SQL STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT to_regclass('public.personal_transfer_in_progress') IS NULL AND (
        (NOT EXISTS(SELECT FROM public.personal_trial)
            AND NOT EXISTS(SELECT FROM public.personal_trial_writer))
       OR EXISTS(SELECT FROM public.personal_trial_writer w JOIN pg_database d ON d.oid=w.bound_db
           WHERE w.seal IS NULL AND w.bound_name=current_database() AND d.datname=w.bound_name
             AND w.bound_table=w.tableoid AND EXISTS(SELECT FROM public.personal_trial)))
$$;

CREATE FUNCTION public.personal_move_blocker() RETURNS text
    LANGUAGE SQL STABLE SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE
      WHEN EXISTS(SELECT FROM public.nodes WHERE environment<>'dev')
        OR EXISTS(SELECT FROM public.organizations) THEN 'not_personal'
      WHEN EXISTS(SELECT FROM public.jobs WHERE settlement_state='pending'
                   OR execution_state IN ('queued','running','cancelling')) THEN 'pending_job'
      WHEN EXISTS(SELECT FROM public.worker_execution_attempts WHERE state IN ('offered','started','unknown'))
        OR EXISTS(SELECT FROM public.personal_selected_slots) THEN 'uncertain_execution'
      WHEN EXISTS(SELECT FROM public.personal_trial_holds WHERE charge IS NULL)
        OR EXISTS(SELECT FROM public.wallets WHERE reserved_gift<>0 OR reserved_purchased<>0 OR reserved_earned<>0)
        OR EXISTS(SELECT FROM public.budget_roots WHERE reserved<>0) THEN 'reserved_funds'
      WHEN EXISTS(SELECT FROM public.test_checkout_orders WHERE state NOT IN ('cancelled','expired','credited'))
        OR EXISTS(SELECT FROM public.test_refund_orders WHERE state NOT IN ('cancelled','failed','succeeded'))
        THEN 'pending_payment'
      WHEN EXISTS(SELECT FROM public.ledger_transactions t LEFT JOIN public.ledger_entries e USING(transaction_id)
                 GROUP BY t.transaction_id HAVING sum(e.amount::numeric) IS DISTINCT FROM 0::numeric)
        THEN 'ledger_mismatch'
      WHEN EXISTS(SELECT FROM public.worker_sessions WHERE expires_at>statement_timestamp())
        THEN 'worker_lease'
      ELSE NULL END
$$;
