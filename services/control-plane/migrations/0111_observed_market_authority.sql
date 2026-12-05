-- The quote path holds the owner binding from the last observation check through commit.
-- Business authorization is separately checked in the caller's current session transaction.
CREATE FUNCTION public.orange_require_market_observation(p_owner text,p_expected jsonb) RETURNS void
    LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
DECLARE result jsonb;
BEGIN
    IF NOT has_table_privilege(session_user,'public.owner_route_bindings','SELECT')
       OR NOT has_table_privilege(session_user,'public.quotes','INSERT') THEN
        RAISE EXCEPTION 'quote writer privileges required' USING ERRCODE='42501';
    END IF;
    SELECT jsonb_build_object('owner_id',b.owner_id,'state',b.state,'home_domain',b.home_domain,
                              'authority_epoch',b.authority_epoch::text,'policy_version',b.policy_version::text)
      INTO result FROM orange_authority.bindings b JOIN public.owners o USING(owner_id)
     WHERE b.owner_id=p_owner AND o.state='active' FOR SHARE OF b,o;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'owner authority unavailable' USING ERRCODE='OA070';
    END IF;
    IF result IS DISTINCT FROM p_expected OR result->>'state'='fenced' THEN
        RAISE EXCEPTION 'owner market authority changed' USING ERRCODE='OA077';
    END IF;
    PERFORM orange_authority.require_writer(p_owner);
END $$;
