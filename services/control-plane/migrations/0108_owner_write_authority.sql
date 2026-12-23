-- A binding supplements infrastructure fencing. All writes here occur on one PostgreSQL timeline.
CREATE SCHEMA orange_authority;
REVOKE ALL ON SCHEMA orange_authority FROM PUBLIC;
LOCK TABLE public.owners IN SHARE ROW EXCLUSIVE MODE;

CREATE TABLE orange_authority.bindings (
    owner_id text PRIMARY KEY REFERENCES public.owners(owner_id) ON DELETE CASCADE DEFERRABLE INITIALLY DEFERRED,
    state text NOT NULL DEFAULT 'legacy' CHECK (state IN ('legacy','fenced','active')),
    authority_epoch bigint NOT NULL DEFAULT 0 CHECK (authority_epoch>=0),
    home_domain text CHECK (home_domain IN ('us','jp','cn','hk')),
    policy_version bigint CHECK (policy_version>0),
    writer_login name,
    writer_oid oid,
    hold_digest text CHECK (hold_digest ~ '^[0-9a-f]{64}$'),
    CHECK ((authority_epoch=0)=(home_domain IS NULL)),
    CHECK ((home_domain IS NULL)=(policy_version IS NULL)),
    CHECK ((state='active')=(writer_login IS NOT NULL)),
    CHECK ((writer_login IS NULL)=(writer_oid IS NULL)),
    CHECK ((state='legacy')=(hold_digest IS NULL)),
    CHECK (state<>'active' OR authority_epoch>0)
);

CREATE TABLE orange_authority.transitions (
    owner_id text NOT NULL REFERENCES public.owners(owner_id),
    authority_epoch bigint NOT NULL CHECK (authority_epoch>=0),
    action text NOT NULL CHECK (action IN ('hold','activate')),
    evidence_sha256 text NOT NULL CHECK (evidence_sha256 ~ '^[0-9a-f]{64}$'),
    home_domain text, policy_version bigint, writer_login name, writer_oid oid,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY(owner_id,authority_epoch,action),
    CHECK ((action='activate')=(writer_login IS NOT NULL)),
    CHECK ((writer_login IS NULL)=(writer_oid IS NULL))
);
CREATE UNIQUE INDEX authority_distinct_writer_name ON orange_authority.transitions(owner_id,writer_login)
    WHERE action='activate';
CREATE UNIQUE INDEX authority_distinct_writer_oid ON orange_authority.transitions(owner_id,writer_oid)
    WHERE action='activate';
CREATE TRIGGER immutable_authority_history BEFORE UPDATE OR DELETE ON orange_authority.transitions
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();

INSERT INTO orange_authority.bindings(owner_id) SELECT owner_id FROM public.owners;
CREATE FUNCTION orange_authority.new_owner() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    -- A writable CTE may create a wallet before any AFTER trigger on owners runs.
    -- Its deferred parent FK is checked on commit, and an owner upsert preserves its binding.
    INSERT INTO orange_authority.bindings(owner_id) VALUES (NEW.owner_id) ON CONFLICT (owner_id) DO NOTHING;
    RETURN NEW;
END $$;
CREATE TRIGGER initialize_owner_write_authority BEFORE INSERT ON public.owners
    FOR EACH ROW EXECUTE FUNCTION orange_authority.new_owner();

-- Only the migration owner or a separately provisioned operations role may change authority.
CREATE FUNCTION orange_authority.hold(p_owner text,p_epoch bigint,p_evidence text) RETURNS bigint
    LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE b orange_authority.bindings%ROWTYPE;
BEGIN
    IF p_epoch IS NULL OR p_evidence IS NULL OR p_evidence !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid authority hold' USING ERRCODE='22023';
    END IF;
    SELECT * INTO STRICT b FROM orange_authority.bindings WHERE owner_id=p_owner FOR UPDATE;
    IF b.authority_epoch<>p_epoch OR (b.state='fenced' AND b.hold_digest<>p_evidence) THEN
        RAISE EXCEPTION 'stale authority hold' USING ERRCODE='OA071';
    END IF;
    IF b.state<>'fenced' THEN
        UPDATE orange_authority.bindings SET state='fenced',hold_digest=p_evidence,writer_login=NULL,writer_oid=NULL
            WHERE owner_id=p_owner;
        INSERT INTO orange_authority.transitions(owner_id,authority_epoch,action,evidence_sha256,home_domain,policy_version)
            VALUES (p_owner,p_epoch,'hold',p_evidence,b.home_domain,b.policy_version);
    END IF;
    RETURN p_epoch;
END $$;

CREATE FUNCTION orange_authority.activate(p_owner text,p_epoch bigint,p_hold text,p_domain text,
    p_policy bigint,p_login text,p_evidence text) RETURNS bigint
    LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE b orange_authority.bindings%ROWTYPE;
        writer pg_catalog.pg_roles%ROWTYPE;
BEGIN
    IF p_epoch IS NULL OR p_epoch<0 OR p_epoch=9223372036854775807 OR p_policy IS NULL OR p_policy<1
       OR p_domain IS NULL OR p_domain NOT IN ('us','jp','cn','hk') OR p_login IS NULL OR octet_length(p_login) NOT BETWEEN 1 AND 63
       OR p_hold IS NULL OR p_hold !~ '^[0-9a-f]{64}$' OR p_evidence IS NULL OR p_evidence !~ '^[0-9a-f]{64}$' THEN
        RAISE EXCEPTION 'invalid activation input' USING ERRCODE='22023';
    END IF;
    SELECT * INTO STRICT b FROM orange_authority.bindings WHERE owner_id=p_owner FOR UPDATE;
    SELECT * INTO writer FROM pg_catalog.pg_roles WHERE rolname::text=p_login;
    IF NOT FOUND OR NOT writer.rolcanlogin OR writer.rolsuper OR writer.rolcreaterole OR writer.rolreplication
       OR writer.rolbypassrls OR pg_has_role(writer.oid,
           (SELECT relowner FROM pg_catalog.pg_class WHERE oid='orange_authority.bindings'::regclass),'MEMBER') THEN
        RAISE EXCEPTION 'dedicated writer login required' USING ERRCODE='OA071';
    END IF;
    IF has_schema_privilege(writer.oid,'orange_authority','CREATE') OR EXISTS (
        SELECT FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace ns ON ns.oid=c.relnamespace
         WHERE (ns.nspname='orange_authority' AND c.relkind='r'
                AND has_table_privilege(writer.oid,c.oid,'INSERT,UPDATE,DELETE,TRUNCATE,TRIGGER'))
            OR (ns.nspname='public' AND c.relname IN ('wallets','budget_roots','quotes','jobs','idempotency','ledger_transactions',
                    'ledger_entries','test_checkout_orders','test_refund_orders','personal_automation_keys','worker_enrollment_grants')
                AND (pg_has_role(writer.oid,c.relowner,'MEMBER') OR has_table_privilege(writer.oid,c.oid,'TRUNCATE,TRIGGER')))
    ) THEN
        RAISE EXCEPTION 'writer has administrative authority over protected data' USING ERRCODE='OA071';
    END IF;
    IF b.state='active' AND b.authority_epoch=p_epoch+1 AND b.writer_oid=writer.oid AND b.writer_login=writer.rolname
       AND b.home_domain=p_domain AND b.policy_version=p_policy AND b.hold_digest=p_hold
       AND EXISTS (SELECT FROM orange_authority.transitions WHERE owner_id=p_owner AND authority_epoch=b.authority_epoch
                   AND action='activate' AND evidence_sha256=p_evidence) THEN
        RETURN b.authority_epoch;
    END IF;
    IF b.state<>'fenced' OR b.authority_epoch<>p_epoch OR b.hold_digest IS DISTINCT FROM p_hold
       OR (b.home_domain IS NOT NULL AND b.home_domain<>p_domain) OR p_policy<b.policy_version
       OR EXISTS (SELECT FROM orange_authority.transitions WHERE owner_id=p_owner AND action='activate'
                  AND (writer_login=writer.rolname OR writer_oid=writer.oid)) THEN
        RAISE EXCEPTION 'stale authority or previously used writer' USING ERRCODE='OA071';
    END IF;
    INSERT INTO orange_authority.transitions(owner_id,authority_epoch,action,evidence_sha256,home_domain,policy_version,writer_login,writer_oid)
        VALUES (p_owner,p_epoch+1,'activate',p_evidence,p_domain,p_policy,writer.rolname,writer.oid);
    UPDATE orange_authority.bindings SET state='active',authority_epoch=p_epoch+1,home_domain=p_domain,policy_version=p_policy,
        writer_login=writer.rolname,writer_oid=writer.oid WHERE owner_id=p_owner;
    RETURN p_epoch+1;
END $$;

CREATE FUNCTION orange_authority.require_writer(p_owner text) RETURNS void LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE b orange_authority.bindings%ROWTYPE;
BEGIN
    -- A materialized row exists even for legacy owners. The lock lasts through commit;
    -- a transaction on a stale repeatable-read snapshot gets a serialization failure.
    SELECT * INTO b FROM orange_authority.bindings WHERE owner_id=p_owner FOR SHARE;
    IF NOT FOUND OR b.state='fenced' OR (b.state='active' AND
        (b.writer_login<>session_user OR b.writer_oid<>to_regrole(quote_ident(session_user))::oid)) THEN
        RAISE EXCEPTION 'owner writer authority unavailable' USING ERRCODE='OA070';
    END IF;
END $$;

CREATE FUNCTION orange_authority.guard_owner_write() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_OP='DELETE' THEN
        PERFORM orange_authority.require_writer(OLD.owner_id);
        RETURN OLD;
    END IF;
    IF TG_OP='UPDATE' AND OLD.owner_id IS DISTINCT FROM NEW.owner_id THEN
        PERFORM orange_authority.require_writer(least(OLD.owner_id,NEW.owner_id));
        PERFORM orange_authority.require_writer(greatest(OLD.owner_id,NEW.owner_id));
    ELSE
        PERFORM orange_authority.require_writer(NEW.owner_id);
    END IF;
    RETURN NEW;
END $$;

CREATE FUNCTION orange_authority.guard_posting() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE account_owner text;
        posting_owner text;
BEGIN
    SELECT owner_id INTO account_owner FROM public.ledger_transactions WHERE transaction_id=NEW.transaction_id;
    -- Preserve the original immediate foreign-key refusal for a missing parent.
    IF FOUND THEN
        PERFORM orange_authority.require_writer(account_owner);
        -- A legacy payer's transaction can also credit a separately fenced provider.
        -- Match only the wallet buckets used by the reconciling ledger. Owner IDs may contain colons.
        posting_owner=substring(NEW.account FROM '^(.+):(gift:(available|reserved)|earned:(available|reserved|pending)|purchased:(available|reserved|refund-held))$');
        IF posting_owner IS NOT NULL AND posting_owner<>account_owner THEN
            PERFORM orange_authority.require_writer(posting_owner);
        END IF;
    END IF;
    RETURN NEW;
END $$;
DO $$
DECLARE rel text;
BEGIN
    FOREACH rel IN ARRAY ARRAY['wallets','budget_roots','quotes','jobs','idempotency','ledger_transactions',
                                'test_checkout_orders','test_refund_orders'] LOOP
        EXECUTE format('CREATE TRIGGER guard_owner_write BEFORE INSERT OR UPDATE OR DELETE ON public.%I
            FOR EACH ROW EXECUTE FUNCTION orange_authority.guard_owner_write()',rel);
    END LOOP;
END $$;
CREATE TRIGGER guard_owner_posting BEFORE INSERT ON public.ledger_entries
    FOR EACH ROW EXECUTE FUNCTION orange_authority.guard_posting();
CREATE TRIGGER guard_owner_key_issue BEFORE INSERT OR UPDATE ON public.personal_automation_keys
    FOR EACH ROW WHEN (NEW.revoked_unix IS NULL AND NEW.verifier IS NOT NULL)
    EXECUTE FUNCTION orange_authority.guard_owner_write();
CREATE TRIGGER guard_owner_enrollment_issue BEFORE INSERT OR UPDATE ON public.worker_enrollment_grants
    FOR EACH ROW WHEN (NEW.state='authorized') EXECUTE FUNCTION orange_authority.guard_owner_write();
-- The existing public submit command already carries an immutable issued quote ID.
-- Stamp that quote at issuance so even a current writer cannot redeem an earlier generation.
CREATE TABLE orange_authority.quote_origins (
    quote_id text PRIMARY KEY REFERENCES public.quotes(quote_id),
    owner_id text NOT NULL, authority_epoch bigint NOT NULL,
    action text NOT NULL DEFAULT 'activate' CHECK (action='activate'),
    FOREIGN KEY(owner_id,authority_epoch,action) REFERENCES orange_authority.transitions(owner_id,authority_epoch,action)
);
CREATE TRIGGER immutable_quote_origin BEFORE UPDATE OR DELETE ON orange_authority.quote_origins
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE FUNCTION orange_authority.record_quote_origin() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO orange_authority.quote_origins(quote_id,owner_id,authority_epoch)
        SELECT NEW.quote_id,owner_id,authority_epoch FROM orange_authority.bindings
        WHERE owner_id=NEW.owner_id AND state='active';
    RETURN NEW;
END $$;
CREATE TRIGGER record_owner_quote_origin AFTER INSERT ON public.quotes
    FOR EACH ROW EXECUTE FUNCTION orange_authority.record_quote_origin();

-- Keep the original execution authority independently of later writer rotations.
CREATE TABLE orange_authority.job_origins (
    job_id text PRIMARY KEY REFERENCES public.jobs(job_id),
    owner_id text NOT NULL, authority_epoch bigint NOT NULL,
    action text NOT NULL DEFAULT 'activate' CHECK (action='activate'),
    FOREIGN KEY(owner_id,authority_epoch,action) REFERENCES orange_authority.transitions(owner_id,authority_epoch,action)
);
CREATE TRIGGER immutable_job_origin BEFORE UPDATE OR DELETE ON orange_authority.job_origins
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE FUNCTION orange_authority.record_job_origin() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
    SET search_path=pg_catalog,pg_temp AS $$
DECLARE active_epoch bigint;
BEGIN
    SELECT authority_epoch INTO active_epoch FROM orange_authority.bindings
        WHERE owner_id=NEW.owner_id AND state='active';
    IF FOUND THEN
        IF NOT EXISTS (SELECT FROM orange_authority.quote_origins WHERE quote_id=NEW.quote_id
                       AND owner_id=NEW.owner_id AND authority_epoch=active_epoch) THEN
            RAISE EXCEPTION 'quote authority generation changed' USING ERRCODE='OA072';
        END IF;
        INSERT INTO orange_authority.job_origins(job_id,owner_id,authority_epoch) VALUES(NEW.job_id,NEW.owner_id,active_epoch);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER record_owner_job_origin AFTER INSERT ON public.jobs
    FOR EACH ROW EXECUTE FUNCTION orange_authority.record_job_origin();
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA orange_authority FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA orange_authority FROM PUBLIC;
