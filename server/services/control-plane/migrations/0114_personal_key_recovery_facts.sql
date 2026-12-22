-- A recovery reader compares the identities and effective grants of both registries
-- without SELECT on labels, users, verifiers, or raw credential metadata.
CREATE VIEW public.personal_key_recovery_facts WITH (security_barrier=true) AS
SELECT keys.registry,
       pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
           pg_catalog.jsonb_build_array(keys.user_id,keys.key_id)::text,'UTF8')),'hex') AS identity_digest,
       pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(
           pg_catalog.jsonb_build_array(keys.grant_record,u.active,u.personal_owner_id,o.state)::text,'UTF8')),'hex') AS grant_digest
  FROM (
    SELECT 'account'::text AS registry,k.user_id,k.key_id,k.owner_id,pg_catalog.to_jsonb(k) AS grant_record FROM public.personal_automation_keys k
    UNION ALL
    SELECT 'provider'::text,k.user_id,k.key_id,k.owner_id,pg_catalog.to_jsonb(k) FROM public.provider_income_keys k
  ) keys
  JOIN public.users u ON u.user_id=keys.user_id
  JOIN public.owners o ON o.owner_id=keys.owner_id;
REVOKE ALL ON public.personal_key_recovery_facts FROM PUBLIC;
