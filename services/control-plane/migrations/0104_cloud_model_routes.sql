-- Existing plans retain the request shape originally approved by their owner.
ALTER TABLE cloud_model_plans ADD COLUMN provider_route jsonb;
ALTER TABLE cloud_model_plans ADD CONSTRAINT cloud_model_route_matches_plan CHECK (
  provider_route IS NULL OR (
    jsonb_typeof(provider_route)='object'
    AND (provider_route @> '{"schema_version":1,"policy":"cloud_allowed","protocol":"MP-04","endpoint":{"kind":"orange_inference_job"}}')
    AND (provider_route->>'model_version' IS NOT DISTINCT FROM model_version)
    AND (provider_route#>>'{endpoint,owner_id}' IS NOT DISTINCT FROM owner_id)
    AND COALESCE((provider_route->>'capability_sha256') ~ '^[0-9a-f]{64}$',false)
    AND COALESCE(length(provider_route#>>'{endpoint,user_id}')>0,false)
    AND COALESCE(length(provider_route#>>'{endpoint,root_budget_id}')>0,false)
  )
);

CREATE FUNCTION check_hosted_provider_scope() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.provider_route IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM cloud_runs r WHERE r.run_id=NEW.run_id AND r.owner_id=NEW.owner_id
      AND r.user_id=NEW.provider_route#>>'{endpoint,user_id}'
      AND r.root_budget_id=NEW.provider_route#>>'{endpoint,root_budget_id}'
  ) THEN RAISE EXCEPTION 'model provider scope differs from Run'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER validate_cloud_model_route BEFORE INSERT ON cloud_model_plans
FOR EACH ROW EXECUTE FUNCTION check_hosted_provider_scope();
