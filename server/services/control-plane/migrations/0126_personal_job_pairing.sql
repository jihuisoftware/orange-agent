-- 116..125 belong to a separate, paused migration history. Keep the 115
-- personal history immutable and require its grant schema on this branch.
ALTER TABLE public.user_auth_flows
    ADD COLUMN job_pairing_id uuid,
    ADD COLUMN job_pairing_verifier text,
    ADD CONSTRAINT paired_flow_complete CHECK (
        (job_pairing_id IS NULL AND job_pairing_verifier IS NULL) OR
        (job_pairing_id IS NOT NULL AND job_pairing_verifier IS NOT NULL AND job_pairing_verifier ~ '^[0-9a-f]{64}$')
    );
CREATE TABLE public.personal_job_pairings (
    pairing_id uuid PRIMARY KEY,
    session_id text NOT NULL UNIQUE REFERENCES public.user_sessions(session_id) ON DELETE CASCADE,
    user_id text NOT NULL REFERENCES public.users(user_id),
    owner_id text NOT NULL REFERENCES public.owners(owner_id),
    verifier text NOT NULL UNIQUE CHECK (verifier ~ '^[0-9a-f]{64}$'),
    proof_hash text UNIQUE CHECK (proof_hash ~ '^[0-9a-f]{64}$'),
    expires_unix bigint NOT NULL,
    accepted boolean NOT NULL DEFAULT false,
    CHECK ((proof_hash IS NULL) = accepted)
);
CREATE INDEX job_pairing_expiry ON public.personal_job_pairings(expires_unix) WHERE NOT accepted;
CREATE INDEX job_pairing_owner ON public.personal_job_pairings(owner_id);
CREATE TRIGGER guard_job_pairing BEFORE INSERT OR UPDATE ON public.personal_job_pairings
    FOR EACH ROW EXECUTE FUNCTION orange_authority.guard_owner_write();
-- If authority is withdrawn before the user confirms, reactivation must not
-- resurrect the previously displayed proof.
CREATE FUNCTION public.invalidate_job_pairing() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_RELID='public.users'::regclass THEN
        DELETE FROM public.personal_job_pairings WHERE user_id=OLD.user_id AND NOT accepted;
    ELSIF TG_RELID='public.owners'::regclass THEN
        DELETE FROM public.personal_job_pairings WHERE owner_id=OLD.owner_id AND NOT accepted;
    ELSE
        RAISE EXCEPTION 'unexpected relation' USING ERRCODE='42501';
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.invalidate_job_pairing() FROM PUBLIC;
CREATE TRIGGER invalidate_personal_pairing_user AFTER UPDATE ON public.users
    FOR EACH ROW WHEN ((OLD.active AND NOT NEW.active) OR OLD.personal_owner_id IS DISTINCT FROM NEW.personal_owner_id)
    EXECUTE FUNCTION public.invalidate_job_pairing();
CREATE TRIGGER invalidate_personal_pairing_owner AFTER UPDATE ON public.owners
    FOR EACH ROW WHEN (OLD.state='active' AND NEW.state<>'active')
    EXECUTE FUNCTION public.invalidate_job_pairing();
