-- Site evidence and allowed inference recipients are provisioned by trusted operations.
-- Ordinary device registrations and IP locations do not establish a verified site.
-- These existing issuer checks also run under the restricted search path of
-- the routing functions. Keep their legacy policy and resolve only catalogued objects.
CREATE OR REPLACE FUNCTION public.worker_trust_path_allowed(keys text[]) RETURNS boolean LANGUAGE sql STABLE
    SET search_path=pg_catalog,pg_temp AS $$
    SELECT NOT EXISTS (SELECT FROM public.worker_issuer_withdrawals)
        OR (coalesce(cardinality(keys),0)>0 AND NOT EXISTS (
            SELECT FROM public.worker_issuer_withdrawals w WHERE w.signing_key_sha256=ANY(keys)))
$$;
CREATE OR REPLACE FUNCTION public.worker_control_path_allowed(node text,sid text,fingerprint text) RETURNS boolean LANGUAGE sql STABLE
    SET search_path=pg_catalog,pg_temp AS $$
    SELECT public.worker_trust_path_allowed((SELECT t.signing_keys FROM public.worker_control_trust_paths t
        WHERE t.node_id=node AND t.session_id=sid AND t.certificate_sha256=fingerprint))
$$;
CREATE OR REPLACE FUNCTION public.lock_worker_issuer_policy() RETURNS void LANGUAGE plpgsql VOLATILE
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    PERFORM singleton FROM public.worker_issuer_policy_version WHERE singleton FOR SHARE;
END $$;

-- Older input readers keep prepared SELECT s.* statements across online migrations.
-- Keep the existing session row type unchanged. Only a current gateway records an
-- exact claim here. Replacing the session with an old gateway leaves a non-matching mark.
CREATE TABLE public.worker_inference_route_sessions (
    node_id text PRIMARY KEY REFERENCES public.worker_sessions(node_id) ON DELETE CASCADE,
    gateway_instance_id text NOT NULL, session_id text NOT NULL UNIQUE,
    connection_epoch bigint NOT NULL CHECK(connection_epoch>0),
    certificate_sha256 text NOT NULL REFERENCES public.worker_credentials(certificate_sha256)
);
CREATE TABLE orange_authority.inference_policies (
    owner_id text NOT NULL REFERENCES public.owners(owner_id),
    home_domain text NOT NULL CHECK (home_domain IN ('us','jp','cn','hk')),
    policy_version bigint NOT NULL CHECK (policy_version>0),
    environment text NOT NULL CHECK(environment IN ('dev','staging','production')),
    allowed_domains text[] NOT NULL CHECK (cardinality(allowed_domains)<=4 AND
        array_position(allowed_domains,NULL) IS NULL AND allowed_domains <@ ARRAY['us','jp','cn','hk']::text[]),
    consent_sha256 text NOT NULL CHECK (consent_sha256 ~ '^[0-9a-f]{64}$'),
    PRIMARY KEY(owner_id,policy_version)
);
CREATE FUNCTION orange_authority.check_inference_policy() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE b orange_authority.bindings%ROWTYPE;
BEGIN
    SELECT * INTO STRICT b FROM orange_authority.bindings WHERE owner_id=NEW.owner_id FOR UPDATE;
    IF b.state<>'fenced' OR NEW.policy_version<=coalesce(b.policy_version,0)
       OR (b.home_domain IS NOT NULL AND NEW.home_domain<>b.home_domain)
       OR cardinality(NEW.allowed_domains)<>(SELECT count(DISTINCT domain) FROM unnest(NEW.allowed_domains) AS d(domain)) THEN
        RAISE EXCEPTION 'invalid inference policy transition' USING ERRCODE='OA073';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER verify_inference_policy BEFORE INSERT ON orange_authority.inference_policies
    FOR EACH ROW EXECUTE FUNCTION orange_authority.check_inference_policy();
CREATE TRIGGER immutable_inference_policy BEFORE UPDATE OR DELETE ON orange_authority.inference_policies
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();

CREATE TABLE orange_authority.processing_sites (
    evidence_id uuid PRIMARY KEY,
    node_id text NOT NULL REFERENCES public.nodes(node_id),
    provider_owner_id text NOT NULL REFERENCES public.owners(owner_id),
    certificate_sha256 text NOT NULL REFERENCES public.worker_credentials(certificate_sha256),
    environment text NOT NULL CHECK(environment IN ('dev','staging','production')),
    processing_domain text NOT NULL CHECK(processing_domain IN ('us','jp','cn','hk')),
    evidence_sha256 text NOT NULL CHECK(evidence_sha256 ~ '^[0-9a-f]{64}$'),
    valid_from timestamptz NOT NULL,valid_until timestamptz NOT NULL,
    revoked_at timestamptz,
    CHECK(isfinite(valid_from) AND isfinite(valid_until) AND valid_until>valid_from)
);
CREATE UNIQUE INDEX current_processing_site ON orange_authority.processing_sites(node_id,certificate_sha256)
    WHERE revoked_at IS NULL;
CREATE FUNCTION orange_authority.protect_processing_site() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_OP='INSERT' THEN
        IF NEW.revoked_at IS NOT NULL OR NOT EXISTS(
            SELECT FROM public.worker_credentials c JOIN public.nodes n ON n.node_id=c.node_id
            WHERE c.certificate_sha256=NEW.certificate_sha256 AND c.node_id=NEW.node_id
              AND n.owner_id=NEW.provider_owner_id AND n.environment=NEW.environment AND n.region_id=NEW.processing_domain AND c.active
              AND NEW.valid_from>=c.not_before AND NEW.valid_until<=c.expires_at FOR SHARE OF n,c) THEN
            RAISE EXCEPTION 'unmatched site recipient' USING ERRCODE='OA073';
        END IF;
    ELSIF TG_OP='DELETE' OR OLD.revoked_at IS NOT NULL OR NEW.revoked_at IS NULL
       OR (to_jsonb(OLD)-'revoked_at')<>(to_jsonb(NEW)-'revoked_at') THEN
        RAISE EXCEPTION 'immutable processing site evidence' USING ERRCODE='OA073';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER processing_site_identity BEFORE INSERT OR UPDATE OR DELETE ON orange_authority.processing_sites
    FOR EACH ROW EXECUTE FUNCTION orange_authority.protect_processing_site();

-- Moving a registered device away and back does not restore its former site proof.
CREATE FUNCTION orange_authority.withdraw_node_sites() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    UPDATE orange_authority.processing_sites SET revoked_at=clock_timestamp()
     WHERE node_id=OLD.node_id AND revoked_at IS NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER withdraw_relocated_processing_sites AFTER UPDATE OF owner_id,environment,region_id,state ON public.nodes
    FOR EACH ROW WHEN ((OLD.owner_id,OLD.environment,OLD.region_id) IS DISTINCT FROM (NEW.owner_id,NEW.environment,NEW.region_id)
        OR (NEW.state='revoked' AND NEW.state<>OLD.state)) EXECUTE FUNCTION orange_authority.withdraw_node_sites();
CREATE FUNCTION orange_authority.withdraw_credential_site() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    UPDATE orange_authority.processing_sites SET revoked_at=clock_timestamp()
     WHERE certificate_sha256=OLD.certificate_sha256 AND revoked_at IS NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER withdraw_replaced_processing_credential AFTER UPDATE ON public.worker_credentials
    FOR EACH ROW WHEN ((OLD.node_id,OLD.enrollment_user_id,OLD.not_before,OLD.expires_at,OLD.active)
        IS DISTINCT FROM (NEW.node_id,NEW.enrollment_user_id,NEW.not_before,NEW.expires_at,NEW.active))
    EXECUTE FUNCTION orange_authority.withdraw_credential_site();

CREATE TABLE orange_authority.inference_quote_routes (
    quote_id text PRIMARY KEY REFERENCES public.quotes(quote_id),
    owner_id text NOT NULL, policy_version bigint NOT NULL, authority_epoch bigint NOT NULL,
    evidence_id uuid NOT NULL REFERENCES orange_authority.processing_sites(evidence_id),
    FOREIGN KEY(owner_id,policy_version) REFERENCES orange_authority.inference_policies(owner_id,policy_version)
);
CREATE TRIGGER immutable_inference_quote_route BEFORE UPDATE OR DELETE ON orange_authority.inference_quote_routes
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();

-- Persist the ambiguous outcome even if a gateway exits before its next heartbeat.
-- Unknown remains occupied and keeps its financial hold until ordinary cleanup settles it.
CREATE FUNCTION orange_authority.quarantine_site_attempts() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    WITH changed AS (
        UPDATE public.worker_execution_attempts a SET state='unknown' FROM public.jobs j
          JOIN orange_authority.inference_quote_routes pin USING(quote_id)
         WHERE pin.evidence_id=NEW.evidence_id AND a.job_id=j.job_id AND a.state IN ('offered','started')
        RETURNING a.attempt_id
    ) INSERT INTO public.worker_execution_events(event_id,attempt_id,kind)
        SELECT gen_random_uuid()::text,attempt_id,'processing_route.withdrawn_unknown' FROM changed;
    RETURN NEW;
END $$;
CREATE TRIGGER quarantine_withdrawn_site_attempts AFTER UPDATE OF revoked_at ON orange_authority.processing_sites
    FOR EACH ROW WHEN (OLD.revoked_at IS NULL AND NEW.revoked_at IS NOT NULL)
    EXECUTE FUNCTION orange_authority.quarantine_site_attempts();
CREATE FUNCTION orange_authority.quarantine_fenced_inference() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    WITH changed AS (
        UPDATE public.worker_execution_attempts a SET state='unknown' FROM public.jobs j
         WHERE j.owner_id=NEW.owner_id AND a.job_id=j.job_id AND a.state IN ('offered','started')
        RETURNING a.attempt_id
    ) INSERT INTO public.worker_execution_events(event_id,attempt_id,kind)
        SELECT gen_random_uuid()::text,attempt_id,'processing_route.fenced_unknown' FROM changed;
    RETURN NEW;
END $$;
CREATE TRIGGER quarantine_on_account_hold AFTER UPDATE OF state ON orange_authority.bindings
    FOR EACH ROW WHEN (OLD.state<>'fenced' AND NEW.state='fenced')
    EXECUTE FUNCTION orange_authority.quarantine_fenced_inference();

CREATE VIEW orange_authority.current_inference_targets AS
    SELECT b.owner_id,b.authority_epoch,b.policy_version,a.node_id,a.evidence_id,a.certificate_sha256,
           a.processing_domain,least(a.valid_until,c.expires_at) AS valid_until
      FROM orange_authority.bindings b JOIN orange_authority.inference_policies p
        ON (p.owner_id,p.policy_version,p.home_domain)=(b.owner_id,b.policy_version,b.home_domain)
      JOIN orange_authority.processing_sites a ON a.processing_domain=ANY(p.allowed_domains) AND a.environment=p.environment
      JOIN public.nodes n ON (n.node_id,n.owner_id,n.environment,n.region_id)=(a.node_id,a.provider_owner_id,a.environment,a.processing_domain)
      JOIN public.worker_credentials c ON (c.node_id,c.certificate_sha256)=(a.node_id,a.certificate_sha256)
      JOIN public.worker_sessions s ON (s.node_id,s.certificate_sha256)=(a.node_id,a.certificate_sha256)
      JOIN public.worker_inference_route_sessions marked
        ON (marked.node_id,marked.gateway_instance_id,marked.session_id,marked.connection_epoch,marked.certificate_sha256)
          =(s.node_id,s.gateway_instance_id,s.session_id,s.connection_epoch,s.certificate_sha256)
     WHERE b.state='active' AND a.revoked_at IS NULL AND n.state='online' AND c.active
       AND s.expires_at>clock_timestamp()
       AND public.worker_control_path_allowed(s.node_id,s.session_id,s.certificate_sha256)
       AND a.valid_from<=clock_timestamp() AND c.not_before<=clock_timestamp()
       AND least(a.valid_until,c.expires_at)>clock_timestamp();

-- Metadata filtering on the authenticated owner's price query. The authoritative
-- write below locks and pins the actual recipient again in the quotation transaction.
CREATE FUNCTION public.orange_inference_candidate(p_owner text,p_node text) RETURNS boolean LANGUAGE sql VOLATILE SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS(SELECT FROM orange_authority.bindings WHERE owner_id=p_owner AND state='legacy')
        OR EXISTS(SELECT FROM orange_authority.current_inference_targets WHERE owner_id=p_owner AND node_id=p_node)
$$;
CREATE FUNCTION orange_authority.pin_inference_quote() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE b orange_authority.bindings%ROWTYPE;
        evidence uuid;
BEGIN
    SELECT b0.* INTO STRICT b FROM orange_authority.bindings b0 JOIN public.quotes q USING(owner_id)
        WHERE q.quote_id=NEW.quote_id FOR SHARE OF b0;
    IF b.state='legacy' THEN RETURN NEW; END IF;
    PERFORM public.lock_worker_issuer_policy();
    SELECT t.evidence_id INTO evidence FROM orange_authority.current_inference_targets t
        JOIN orange_authority.quote_origins o ON (o.owner_id,o.authority_epoch)=(t.owner_id,t.authority_epoch)
        WHERE o.quote_id=NEW.quote_id AND t.node_id=NEW.target_node_id AND t.valid_until>=NEW.job_deadline
        AND (NEW.placement_region IS NULL OR NEW.placement_region=t.processing_domain) FOR SHARE OF t;
    IF NOT FOUND THEN RAISE EXCEPTION 'no authorized inference recipient' USING ERRCODE='OA074'; END IF;
    INSERT INTO orange_authority.inference_quote_routes VALUES(NEW.quote_id,b.owner_id,b.policy_version,b.authority_epoch,evidence);
    RETURN NEW;
END $$;
CREATE TRIGGER pin_inference_processing_domain AFTER INSERT ON public.quote_execution_plans
    FOR EACH ROW EXECUTE FUNCTION orange_authority.pin_inference_quote();

CREATE VIEW orange_authority.current_pinned_inference AS
    SELECT pin.quote_id,t.node_id,t.evidence_id,t.certificate_sha256
      FROM orange_authority.inference_quote_routes pin JOIN orange_authority.current_inference_targets t
        ON (t.owner_id,t.authority_epoch,t.policy_version,t.evidence_id)=(pin.owner_id,pin.authority_epoch,pin.policy_version,pin.evidence_id)
      JOIN public.quote_execution_plans plan ON plan.quote_id=pin.quote_id AND plan.target_node_id=t.node_id
     WHERE t.valid_until>=plan.job_deadline AND plan.job_deadline>clock_timestamp();
CREATE FUNCTION public.orange_inference_offer_candidate(p_quote text,p_node text,p_cert text) RETURNS boolean LANGUAGE sql
    VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    SELECT EXISTS(SELECT FROM orange_authority.bindings b JOIN public.quotes q USING(owner_id)
                  WHERE q.quote_id=p_quote AND b.state='legacy') OR EXISTS(
        SELECT FROM orange_authority.current_pinned_inference WHERE quote_id=p_quote AND node_id=p_node AND certificate_sha256=p_cert)
$$;
CREATE FUNCTION public.orange_inference_quote_live(p_quote text,p_node text,p_cert text) RETURNS boolean LANGUAGE plpgsql
    VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE b orange_authority.bindings%ROWTYPE;
BEGIN
    SELECT b0.* INTO b FROM orange_authority.bindings b0 JOIN public.quotes q USING(owner_id)
        WHERE q.quote_id=p_quote FOR SHARE OF b0;
    IF NOT FOUND THEN RETURN false; END IF;
    IF b.state='legacy' THEN RETURN true; END IF;
    IF b.state<>'active' THEN RETURN false; END IF;
    PERFORM public.lock_worker_issuer_policy();
    PERFORM evidence_id FROM orange_authority.current_pinned_inference
        WHERE quote_id=p_quote AND node_id=p_node AND (p_cert IS NULL OR p_cert=certificate_sha256) FOR SHARE;
    RETURN FOUND;
END $$;
CREATE FUNCTION orange_authority.check_inference_submission() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE target text;
BEGIN
    SELECT target_node_id INTO target FROM public.quote_execution_plans WHERE quote_id=NEW.quote_id;
    IF FOUND AND NOT public.orange_inference_quote_live(NEW.quote_id,target,NULL) THEN
        RAISE EXCEPTION 'inference route withdrawn' USING ERRCODE='OA074';
    END IF;
    RETURN NEW;
END $$;
-- Preserve the existing generation error for an earlier quote before reporting an invalid route.
CREATE TRIGGER verify_inference_submission AFTER INSERT ON public.jobs FOR EACH ROW
    EXECUTE FUNCTION orange_authority.check_inference_submission();

CREATE FUNCTION orange_authority.check_attempt_route() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE q text; cert text;
BEGIN
    SELECT quote_id INTO STRICT q FROM public.jobs WHERE job_id=NEW.job_id;
    SELECT certificate_sha256 INTO cert FROM public.worker_sessions WHERE node_id=NEW.node_id
        AND session_id=NEW.session_id AND connection_epoch=NEW.connection_epoch;
    -- An absent session must never be interpreted as the no-certificate submit check.
    IF NOT public.orange_inference_quote_live(q,NEW.node_id,coalesce(cert,'')) THEN
        RAISE EXCEPTION 'inference attempt outside recipient authority' USING ERRCODE='OA074';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER verify_attempt_processing_domain BEFORE INSERT OR UPDATE OF state,lease_expires_at,last_sent_at ON public.worker_execution_attempts
    FOR EACH ROW WHEN (NEW.state IN ('offered','started')) EXECUTE FUNCTION orange_authority.check_attempt_route();
CREATE FUNCTION orange_authority.check_audio_consent_route() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE b orange_authority.bindings%ROWTYPE;
BEGIN
    SELECT * INTO STRICT b FROM orange_authority.bindings WHERE owner_id=NEW.owner_id FOR SHARE;
    IF b.state='legacy' THEN RETURN NEW; END IF;
    PERFORM public.lock_worker_issuer_policy();
    PERFORM t.evidence_id FROM orange_authority.current_inference_targets t
        JOIN public.worker_sessions s USING(node_id,certificate_sha256)
        JOIN public.worker_transcription_profile_observations o ON (o.node_id,o.session_id,o.connection_epoch)=(s.node_id,s.session_id,s.connection_epoch)
        WHERE o.observation_id=NEW.observation_id AND t.owner_id=NEW.owner_id AND t.processing_domain=NEW.region_id
          AND t.valid_until>=NEW.expires_at FOR SHARE OF t,s;
    IF NOT FOUND THEN RAISE EXCEPTION 'audio grant outside recipient authority' USING ERRCODE='OA074'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER verify_audio_consent_processing_domain BEFORE INSERT ON public.transcription_input_grants
    FOR EACH ROW EXECUTE FUNCTION orange_authority.check_audio_consent_route();
-- A bearer object URL can outlive a location revocation or be used by another
-- recipient. Managed owners receive input only on their authenticated Gateway channel.
CREATE FUNCTION public.orange_inference_requires_channel(p_job text) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
    SELECT NOT EXISTS(SELECT FROM public.jobs j JOIN orange_authority.bindings b USING(owner_id)
                      WHERE j.job_id=p_job AND b.state='legacy')
$$;
CREATE FUNCTION orange_authority.block_managed_direct_grant() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE owner_state text;
BEGIN
    SELECT b.state INTO STRICT owner_state FROM public.worker_execution_attempts a JOIN public.jobs j USING(job_id)
        JOIN orange_authority.bindings b ON b.owner_id=j.owner_id WHERE a.attempt_id=NEW.attempt_id FOR SHARE OF b;
    IF owner_state<>'legacy' THEN
        RAISE EXCEPTION 'recipient-bound input channel required' USING ERRCODE='OA075';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER refuse_bearer_inference_grant BEFORE INSERT ON public.worker_input_download_grants
    FOR EACH ROW EXECUTE FUNCTION orange_authority.block_managed_direct_grant();
CREATE FUNCTION orange_authority.require_drained_direct_grants() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS(SELECT FROM public.worker_input_download_grants g JOIN public.worker_execution_attempts a USING(attempt_id)
              JOIN public.jobs j USING(job_id) WHERE j.owner_id=NEW.owner_id
              AND g.expires_unix>floor(extract(epoch FROM clock_timestamp()))::bigint) THEN
        RAISE EXCEPTION 'prior bearer input grants remain live' USING ERRCODE='OA076';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER block_activation_with_live_input_urls BEFORE UPDATE OF state ON orange_authority.bindings
    FOR EACH ROW WHEN (NEW.state='active' AND OLD.state='fenced') EXECUTE FUNCTION orange_authority.require_drained_direct_grants();
-- Existing managed attempts predate any possible recipient pin. Fence them in
-- the same transaction as the new admission triggers, including if no Gateway
-- ever reconnects. Legacy accounts and all financial receipts stay untouched.
WITH changed AS (
    UPDATE public.worker_execution_attempts a SET state='unknown'
      FROM public.jobs j JOIN orange_authority.bindings b ON b.owner_id=j.owner_id
     WHERE a.job_id=j.job_id AND b.state<>'legacy' AND a.state IN ('offered','started')
       AND NOT EXISTS(SELECT FROM orange_authority.inference_quote_routes r WHERE r.quote_id=j.quote_id)
    RETURNING a.attempt_id
)
INSERT INTO public.worker_execution_events(event_id,attempt_id,kind)
    SELECT gen_random_uuid()::text,attempt_id,'processing_route.upgrade_unknown' FROM changed;
REVOKE ALL ON ALL TABLES IN SCHEMA orange_authority FROM PUBLIC;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA orange_authority FROM PUBLIC;
