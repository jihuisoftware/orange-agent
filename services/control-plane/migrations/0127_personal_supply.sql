-- Old approvals always retain their original scope. No grant is widened.
ALTER TABLE public.user_auth_flows ADD COLUMN desktop_scope text NOT NULL DEFAULT 'jobs:read'
    CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage')),
    ADD CHECK (desktop_scope='jobs:read' OR job_pairing_id IS NOT NULL);
ALTER TABLE public.personal_job_pairings ADD COLUMN desktop_scope text NOT NULL DEFAULT 'jobs:read'
    CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage'));
ALTER TABLE public.personal_job_grants ADD COLUMN desktop_scope text NOT NULL DEFAULT 'jobs:read'
    CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage'));

CREATE TABLE public.personal_supply_policy (
    node_id text PRIMARY KEY REFERENCES public.nodes,
    owner_id text NOT NULL REFERENCES public.owners,
    mode text NOT NULL CHECK(mode IN ('enabled','paused','draining')),
    revision bigint NOT NULL CHECK(revision>0),
    changed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE public.personal_supply_changes (
    owner_id text NOT NULL REFERENCES public.owners,
    user_id text NOT NULL REFERENCES public.users,
    request_id uuid NOT NULL,
    node_id text NOT NULL REFERENCES public.nodes,
    action text NOT NULL CHECK(action IN ('pause','drain','resume')),
    prior_revision bigint NOT NULL CHECK(prior_revision>=0),
    node_version bigint NOT NULL CHECK(node_version>0),
    applied_revision bigint NOT NULL CHECK(applied_revision=prior_revision+1),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY(owner_id,request_id),
    UNIQUE(node_id,applied_revision)
);
CREATE INDEX personal_nodes_by_owner ON public.nodes(owner_id, node_id);
CREATE TRIGGER guard_supply_policy BEFORE INSERT OR UPDATE OR DELETE ON public.personal_supply_policy
    FOR EACH ROW EXECUTE FUNCTION orange_authority.guard_owner_write();
CREATE TRIGGER guard_supply_change BEFORE INSERT ON public.personal_supply_changes
    FOR EACH ROW EXECUTE FUNCTION orange_authority.guard_owner_write();
CREATE TRIGGER immutable_supply_change BEFORE UPDATE OR DELETE ON public.personal_supply_changes
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE TRIGGER no_truncate_supply_change BEFORE TRUNCATE ON public.personal_supply_changes
    FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_ledger_mutation();

-- Serialize against the same node lock used by control changes, including
-- earlier gateways. Running work may finish and publish cleanup, never
-- convert a fresh offer to a grant after the provider paused.
CREATE FUNCTION public.guard_personal_dispatch() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NEW.state='offered' OR (NEW.state='started' AND (TG_OP='INSERT' OR OLD.state='offered')) THEN
        PERFORM 1 FROM public.nodes WHERE node_id=NEW.node_id FOR UPDATE;
        IF EXISTS (SELECT FROM public.personal_supply_policy WHERE node_id=NEW.node_id AND mode<>'enabled') THEN
            RAISE EXCEPTION 'provider admission stopped' USING ERRCODE='OA127';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER enforce_personal_dispatch BEFORE INSERT OR UPDATE OF state ON public.worker_execution_attempts
    FOR EACH ROW EXECUTE FUNCTION public.guard_personal_dispatch();
