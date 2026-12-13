-- A separate read-only approval. Prior keys and pending approvals keep their purposes.
ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement'));

-- A personal pagination index only. Amounts and current states are never
-- copied here. Capture the original supplier, never a later holder of a node.
CREATE TABLE public.personal_supply_entries(
    reference uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    job_id text NOT NULL UNIQUE REFERENCES public.jobs,
    owner_id text NOT NULL REFERENCES public.owners,
    user_id text NOT NULL REFERENCES public.users,
    category text NOT NULL CHECK(category IN ('delivered','unsuccessful')),
    modality text NOT NULL CHECK(modality IN ('text','transcription')),
    recorded_at timestamptz NOT NULL
);
CREATE INDEX personal_supply_entries_page ON public.personal_supply_entries(owner_id,user_id,recorded_at DESC,reference DESC);
CREATE INDEX personal_supply_entries_category ON public.personal_supply_entries(owner_id,user_id,category,recorded_at DESC,reference DESC);
CREATE TRIGGER retain_personal_supply_entry BEFORE UPDATE OR DELETE ON public.personal_supply_entries
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE TRIGGER retain_personal_supply_entries BEFORE TRUNCATE ON public.personal_supply_entries
    FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_ledger_mutation();

-- Failure attribution requires a priced, bound execution and its original
-- cleanup release. A queued cancellation or an expired offer is not work.
CREATE VIEW public.personal_supply_sources AS
    SELECT s.job_id,u.personal_owner_id AS owner_id,u.user_id,'delivered'::text AS category,
           d.modality,s.settled_at AS recorded_at
    FROM public.job_settlements s
    JOIN public.current_metered_deliveries d ON d.job_id=s.job_id AND d.provider_owner_id=s.provider_owner_id
    JOIN public.users u ON u.personal_owner_id=s.provider_owner_id
    UNION ALL
    SELECT r.job_id,u.personal_owner_id,u.user_id,'unsuccessful',
           CASE WHEN tm.quote_id IS NOT NULL THEN 'text' ELSE 'transcription' END,r.created_at
    FROM public.job_cleanup_releases r
    JOIN public.jobs j ON j.job_id=r.job_id
    JOIN public.worker_cpu_cleanup_receipts c ON c.job_id=r.job_id AND c.receipt_id=r.cleanup_receipt_id
    JOIN public.worker_execution_attempts a ON a.attempt_id=c.attempt_id AND a.job_id=c.job_id
         AND a.node_id=c.node_id AND a.state='closed'
    JOIN public.quote_execution_plans p ON p.quote_id=j.quote_id AND p.target_node_id=c.node_id
    LEFT JOIN public.quote_metering tm ON tm.quote_id=j.quote_id AND tm.owner_id=j.owner_id
    LEFT JOIN public.transcription_quote_terms tr ON tr.quote_id=j.quote_id AND tr.owner_id=j.owner_id
    JOIN public.users u ON u.personal_owner_id=coalesce(tm.provider_owner_id,tr.provider_owner_id)
    WHERE num_nonnulls(tm.quote_id,tr.quote_id)=1 AND j.execution_state IN ('failed','cancelled')
      AND j.charge=0 AND r.released=j.reserved
      AND NOT EXISTS (SELECT FROM public.job_response_commits d WHERE d.job_id=r.job_id)
      AND NOT EXISTS (SELECT FROM public.job_settlements s WHERE s.job_id=r.job_id);

-- Serialize backfill with existing finalizers, including older API processes.
LOCK TABLE public.jobs IN SHARE ROW EXCLUSIVE MODE;
INSERT INTO public.personal_supply_entries(job_id,owner_id,user_id,category,modality,recorded_at)
    SELECT f.* FROM public.personal_supply_sources f JOIN public.jobs j USING(job_id)
    WHERE j.settlement_state IN ('settled','reversed');

CREATE FUNCTION public.index_personal_supply_entry() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO public.personal_supply_entries(job_id,owner_id,user_id,category,modality,recorded_at)
        SELECT f.* FROM public.personal_supply_sources f WHERE f.job_id=NEW.job_id;
    RETURN NEW;
END $$;
CREATE TRIGGER index_final_personal_supply AFTER UPDATE OF settlement_state ON public.jobs
    FOR EACH ROW WHEN (OLD.settlement_state='pending' AND NEW.settlement_state='settled')
    EXECUTE FUNCTION public.index_personal_supply_entry();
