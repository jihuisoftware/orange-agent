-- Include the provider-only credential ledger in writer privilege checks, including activation replays.
CREATE OR REPLACE FUNCTION orange_authority.activate(p_owner text,p_epoch bigint,p_hold text,p_domain text,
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
                    'ledger_entries','test_checkout_orders','test_refund_orders','personal_automation_keys','provider_income_keys','worker_enrollment_grants')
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
