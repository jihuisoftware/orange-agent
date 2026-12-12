-- A status or management pairing, including an in-flight 127 login, must
-- never acquire authority to stop a running execution.
ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt'));

ALTER TABLE public.personal_supply_changes DROP CONSTRAINT personal_supply_changes_action_check,
    ADD COLUMN interrupt_attempt text REFERENCES public.worker_execution_attempts(attempt_id),
    ADD COLUMN interrupt_token text,
    ADD CHECK (action IN ('pause','drain','resume','interrupt')),
    ADD CHECK (CASE WHEN action='interrupt'
              THEN interrupt_attempt IS NOT NULL AND interrupt_token IS NOT NULL
                   AND interrupt_token ~ '^[0-9a-f]{64}$'
              ELSE interrupt_attempt IS NULL AND interrupt_token IS NULL END);
CREATE UNIQUE INDEX personal_interrupt_once ON public.personal_supply_changes(interrupt_attempt)
    WHERE interrupt_attempt IS NOT NULL;

-- Preserve the unresolved-attempt fence across a lost connection. The existing
-- cleanup handler inserts its validated receipt before closing the attempt.
CREATE FUNCTION public.guard_interrupted_attempt() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS(SELECT FROM public.personal_supply_changes WHERE interrupt_attempt=OLD.attempt_id)
       AND NOT (NEW.state='closed' AND EXISTS(
           SELECT FROM public.worker_cpu_cleanup_receipts
           WHERE attempt_id=OLD.attempt_id AND node_id=OLD.node_id AND job_id=OLD.job_id)) THEN
        RAISE EXCEPTION 'interrupted attempt requires cleanup' USING ERRCODE='OA128';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER preserve_interrupted_attempt BEFORE UPDATE OF state ON public.worker_execution_attempts
    FOR EACH ROW WHEN (OLD.state IN ('started','unknown') AND NEW.state NOT IN ('started','unknown'))
    EXECUTE FUNCTION public.guard_interrupted_attempt();
