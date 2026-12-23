-- The new authority is independent of older read, manage and cancel grants.
ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings'));

-- Once negotiated, a later legacy gateway/session cannot inherit the observation.
CREATE TABLE public.worker_admission (
    node_id text PRIMARY KEY REFERENCES public.nodes,
    session_id text NOT NULL,
    connection_epoch bigint NOT NULL CHECK(connection_epoch>0),
    observation text NOT NULL CHECK(observation IN
        ('checking','ready_auto','ready_manual','ready_continuous','manual_wait','user_active',
         'power_unavailable','idle_unavailable','on_battery','busy')),
    observed_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE public.personal_setting_changes (
    owner_id text NOT NULL REFERENCES public.owners,
    actor_id text NOT NULL REFERENCES public.users,
    request_id uuid NOT NULL,
    node_id text NOT NULL REFERENCES public.nodes,
    kind text NOT NULL CHECK(kind IN ('window','rate')),
    request_digest text NOT NULL CHECK(request_digest ~ '^[0-9a-f]{64}$'),
    revision bigint NOT NULL CHECK(revision>0),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    zone text, days integer, start_minute integer, end_minute integer,
    PRIMARY KEY(owner_id,request_id),
    CHECK(CASE WHEN kind='rate' THEN num_nonnulls(zone,days,start_minute,end_minute)=0
        ELSE num_nonnulls(zone,days,start_minute,end_minute)=4 AND
            ((days=0 AND start_minute=0 AND end_minute=0 AND zone='UTC')
             OR (days BETWEEN 1 AND 127 AND start_minute BETWEEN 0 AND 1439
                 AND end_minute BETWEEN 0 AND 1440 AND start_minute<>end_minute)) END)
);
CREATE UNIQUE INDEX personal_window_revision ON public.personal_setting_changes(node_id,owner_id,revision) WHERE kind='window';
CREATE TRIGGER guard_setting_change BEFORE INSERT ON public.personal_setting_changes
    FOR EACH ROW EXECUTE FUNCTION orange_authority.guard_owner_write();
CREATE TRIGGER immutable_setting_change BEFORE UPDATE OR DELETE ON public.personal_setting_changes
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE TRIGGER no_truncate_setting_change BEFORE TRUNCATE ON public.personal_setting_changes
    FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_ledger_mutation();

-- Monday is bit zero. An overnight tail uses the previous civil day's bit.
-- Convert from an absolute instant: both repeated hours match; skipped minutes
-- are never invented. The upper endpoint is exclusive.
CREATE FUNCTION public.personal_window_open(zone text, days integer, begins integer, ends integer, at_time timestamptz)
RETURNS boolean LANGUAGE plpgsql STABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
DECLARE civil timestamp; d integer; m integer;
BEGIN
    IF days=0 THEN RETURN TRUE; END IF;
    civil:=at_time AT TIME ZONE zone;
    d:=extract(isodow FROM civil)::integer-1;
    m:=extract(hour FROM civil)::integer*60+extract(minute FROM civil)::integer;
    IF begins<ends THEN
        RETURN (days & (1<<d))<>0 AND m>=begins AND m<ends;
    END IF;
    RETURN ((days & (1<<d))<>0 AND m>=begins)
        OR ((days & (1<<((d+6)%7)))<>0 AND m<ends);
EXCEPTION WHEN invalid_parameter_value THEN RETURN FALSE;
END $$;

CREATE FUNCTION public.personal_gate(node_key text, at_time timestamptz)
RETURNS TABLE(local_state text,window_open boolean,zone text,days integer,start_minute integer,end_minute integer,revision bigint)
LANGUAGE sql STABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
    SELECT CASE WHEN a.node_id IS NULL THEN 'legacy'
            WHEN a.session_id IS DISTINCT FROM s.session_id OR a.connection_epoch IS DISTINCT FROM s.connection_epoch
              OR a.observed_at>at_time OR a.observed_at<=at_time-interval '6 seconds' OR s.expires_at<=at_time THEN 'stale'
            ELSE a.observation END,
        coalesce(public.personal_window_open(w.zone,w.days,w.start_minute,w.end_minute,at_time),true),
        coalesce(w.zone,'UTC'),coalesce(w.days,0),coalesce(w.start_minute,0),coalesce(w.end_minute,0),coalesce(w.revision,0)
    FROM public.nodes n
    LEFT JOIN public.worker_sessions s ON s.node_id=n.node_id
    LEFT JOIN public.worker_admission a ON a.node_id=n.node_id
    LEFT JOIN LATERAL (SELECT * FROM public.personal_setting_changes ch
        WHERE ch.node_id=n.node_id AND ch.owner_id=n.owner_id AND ch.kind='window'
        ORDER BY ch.revision DESC LIMIT 1) w ON true
    WHERE n.node_id=node_key
$$;
CREATE FUNCTION public.personal_gate_allows(node_key text, at_time timestamptz)
RETURNS boolean LANGUAGE sql STABLE STRICT SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS(SELECT FROM public.personal_gate(node_key,at_time) g WHERE g.window_open
        AND g.local_state IN ('legacy','ready_auto','ready_manual','ready_continuous'))
$$;

-- All writers, including a gateway from before this migration, must pass
-- the same admission check. Do not stop or reprice a previously granted job.
CREATE OR REPLACE FUNCTION public.guard_personal_dispatch() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF NEW.state='offered' OR (NEW.state='started' AND (TG_OP='INSERT' OR OLD.state='offered')) THEN
        PERFORM 1 FROM public.nodes WHERE node_id=NEW.node_id FOR UPDATE;
        IF EXISTS (SELECT FROM public.personal_supply_policy WHERE node_id=NEW.node_id AND mode<>'enabled') THEN
            RAISE EXCEPTION 'provider admission stopped' USING ERRCODE='OA127';
        END IF;
        IF NOT public.personal_gate_allows(NEW.node_id,clock_timestamp()) THEN
            RAISE EXCEPTION 'provider window closed or local eligibility unavailable' USING ERRCODE='OA129';
        END IF;
    END IF;
    RETURN NEW;
END $$;
