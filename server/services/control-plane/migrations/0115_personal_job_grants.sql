-- A recovery grant is a short-lived, read-only delegation of a live personal
-- session. No task input, session cookie, or credential secret is stored here.
CREATE TABLE public.personal_job_grants (
    grant_id uuid PRIMARY KEY,
    session_id text NOT NULL REFERENCES public.user_sessions(session_id) ON DELETE CASCADE,
    owner_id text NOT NULL REFERENCES public.owners(owner_id),
    user_id text NOT NULL REFERENCES public.users(user_id),
    verifier text UNIQUE CHECK (verifier ~ '^[0-9a-f]{64}$'),
    created_unix bigint NOT NULL,
    expires_unix bigint NOT NULL CHECK (expires_unix > created_unix AND expires_unix <= created_unix + 600),
    revoked boolean NOT NULL DEFAULT false,
    CHECK (revoked OR verifier IS NOT NULL)
);
CREATE INDEX personal_job_grants_by_session ON public.personal_job_grants(session_id) WHERE NOT revoked;
CREATE INDEX personal_job_grants_by_owner ON public.personal_job_grants(owner_id) WHERE NOT revoked;
CREATE TRIGGER guard_personal_job_grant BEFORE INSERT ON public.personal_job_grants
    FOR EACH ROW WHEN (NOT NEW.revoked) EXECUTE FUNCTION orange_authority.guard_owner_write();
CREATE FUNCTION public.protect_personal_job_grant() RETURNS trigger LANGUAGE plpgsql
   SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF OLD.revoked OR NOT NEW.revoked OR (to_jsonb(OLD)-'revoked') <> (to_jsonb(NEW)-'revoked') THEN
        RAISE EXCEPTION 'job read grants may only be revoked' USING ERRCODE='42501';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER protect_personal_job_grant BEFORE UPDATE ON public.personal_job_grants
    FOR EACH ROW EXECUTE FUNCTION public.protect_personal_job_grant();
CREATE FUNCTION public.withdraw_personal_job_grants() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_RELID='public.users'::regclass THEN
        UPDATE public.personal_job_grants SET revoked=true WHERE user_id=OLD.user_id AND NOT revoked;
    ELSIF TG_RELID='public.owners'::regclass THEN
        UPDATE public.personal_job_grants SET revoked=true WHERE owner_id=OLD.owner_id AND NOT revoked;
    ELSIF TG_RELID='public.user_sessions'::regclass THEN
        UPDATE public.personal_job_grants SET revoked=true WHERE session_id=OLD.session_id AND NOT revoked;
    ELSE
        RAISE EXCEPTION 'unexpected grant trigger' USING ERRCODE='42501';
    END IF;
    RETURN NEW;
END $$;
REVOKE ALL ON FUNCTION public.withdraw_personal_job_grants() FROM PUBLIC;
CREATE TRIGGER withdraw_job_grants_user AFTER UPDATE ON public.users
    FOR EACH ROW WHEN ((OLD.active AND NOT NEW.active) OR OLD.personal_owner_id IS DISTINCT FROM NEW.personal_owner_id)
    EXECUTE FUNCTION public.withdraw_personal_job_grants();
CREATE TRIGGER withdraw_job_grants_owner AFTER UPDATE ON public.owners
    FOR EACH ROW WHEN (OLD.state='active' AND NEW.state<>'active') EXECUTE FUNCTION public.withdraw_personal_job_grants();
CREATE TRIGGER withdraw_job_grants_session AFTER UPDATE ON public.user_sessions
    FOR EACH ROW WHEN (NOT OLD.revoked AND NEW.revoked) EXECUTE FUNCTION public.withdraw_personal_job_grants();
