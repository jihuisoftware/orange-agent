-- Unconstrained historical plans retain their original behavior and idempotency digest.
ALTER TABLE quote_execution_plans
    ADD COLUMN placement_region text CHECK(placement_region IN ('us','jp','cn','hk')),
    ADD COLUMN placement_model text,
    ADD COLUMN placement_ceiling bigint CHECK(placement_ceiling>=0),
    ADD CHECK (num_nonnulls(placement_region,placement_model,placement_ceiling) IN (0,3));

CREATE FUNCTION verify_constrained_quote_plan() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM quotes q JOIN text_prices price ON price.price_version=q.price_version
        JOIN nodes n ON n.node_id=price.node_id JOIN reviewed_execution_profiles r USING(execution_profile_id)
        WHERE q.quote_id=NEW.quote_id AND n.node_id=NEW.target_node_id AND r.execution_profile_id=NEW.execution_profile_id
        AND r.model_version_id=NEW.placement_model AND n.environment='dev' AND n.region_id=NEW.placement_region
        AND q.max_amount<=NEW.placement_ceiling FOR SHARE OF n,r
    ) THEN
        RAISE EXCEPTION 'quoted placement no longer available' USING ERRCODE='OA092';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER verify_constrained_quote_plan BEFORE INSERT ON quote_execution_plans
    FOR EACH ROW WHEN (NEW.placement_region IS NOT NULL) EXECUTE FUNCTION verify_constrained_quote_plan();

ALTER TABLE nodes ADD UNIQUE(node_id,environment,region_id);
CREATE TABLE live_text_job_locations (
    job_id text PRIMARY KEY REFERENCES jobs(job_id),
    node_id text NOT NULL,
    environment text NOT NULL CHECK(environment='dev'),
    region_id text NOT NULL,
    CONSTRAINT live_text_location_fk FOREIGN KEY(node_id,environment,region_id) REFERENCES nodes(node_id,environment,region_id)
);
CREATE INDEX live_text_job_locations_node ON live_text_job_locations(node_id);

CREATE FUNCTION pin_text_job_location() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE plan quote_execution_plans%ROWTYPE;
BEGIN
    SELECT * INTO plan FROM quote_execution_plans WHERE quote_id=NEW.quote_id AND placement_region IS NOT NULL;
    IF NOT FOUND THEN RETURN NEW; END IF;
    IF NOT EXISTS (SELECT 1 FROM quotes q JOIN text_prices price ON price.price_version=q.price_version
          JOIN reviewed_execution_profiles r ON r.execution_profile_id=price.execution_profile_id
          WHERE q.quote_id=plan.quote_id AND r.execution_profile_id=plan.execution_profile_id
          AND r.model_version_id=plan.placement_model AND price.enabled AND r.enabled
          AND registry_profile_current(r.execution_profile_id) AND NEW.reserved<=plan.placement_ceiling
          FOR SHARE OF r,price) THEN
        RAISE EXCEPTION 'model placement no longer available' USING ERRCODE='OA092';
    END IF;
    INSERT INTO live_text_job_locations(job_id,node_id,environment,region_id)
        VALUES(NEW.job_id,plan.target_node_id,'dev',plan.placement_region);
    RETURN NEW;
END $$;
CREATE TRIGGER pin_text_job_location AFTER INSERT ON jobs FOR EACH ROW EXECUTE FUNCTION pin_text_job_location();

CREATE FUNCTION protect_live_text_location() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='UPDATE' OR NOT EXISTS (SELECT 1 FROM jobs j WHERE j.job_id=OLD.job_id
        AND j.execution_state IN ('succeeded','failed','cancelled')) OR EXISTS (
        SELECT 1 FROM worker_execution_attempts a WHERE a.job_id=OLD.job_id AND a.state IN ('offered','started','unknown')
    ) THEN
        RAISE EXCEPTION 'bound job location still in use' USING ERRCODE='OA092';
    END IF;
    RETURN OLD;
END $$;
CREATE TRIGGER protect_live_text_location BEFORE UPDATE OR DELETE ON live_text_job_locations
    FOR EACH ROW EXECUTE FUNCTION protect_live_text_location();

CREATE FUNCTION release_finished_text_location() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM live_text_job_locations pin WHERE pin.job_id=NEW.job_id
      AND EXISTS(SELECT 1 FROM jobs j WHERE j.job_id=pin.job_id AND j.execution_state IN ('succeeded','failed','cancelled'))
      AND NOT EXISTS(SELECT 1 FROM worker_execution_attempts a WHERE a.job_id=pin.job_id AND a.state IN ('offered','started','unknown'));
    RETURN NEW;
END $$;
CREATE TRIGGER release_finished_text_job_location AFTER UPDATE OF execution_state ON jobs FOR EACH ROW
    WHEN (NEW.execution_state IN ('succeeded','failed','cancelled')) EXECUTE FUNCTION release_finished_text_location();
CREATE TRIGGER release_closed_text_attempt_location AFTER UPDATE OF state ON worker_execution_attempts FOR EACH ROW
    WHEN (NEW.state IN ('closed','rejected')) EXECUTE FUNCTION release_finished_text_location();

CREATE FUNCTION verify_bound_attempt_location() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE plan quote_execution_plans%ROWTYPE;
BEGIN
    SELECT p.* INTO plan FROM quote_execution_plans p JOIN jobs j USING(quote_id) WHERE j.job_id=NEW.job_id;
    IF plan.placement_region IS NOT NULL AND (NEW.node_id<>plan.target_node_id OR NOT EXISTS(
        SELECT 1 FROM live_text_job_locations t JOIN jobs j USING(job_id) JOIN reviewed_execution_profiles r ON r.execution_profile_id=plan.execution_profile_id
        WHERE t.job_id=NEW.job_id AND t.node_id=NEW.node_id AND t.region_id=plan.placement_region
        AND r.model_version_id=plan.placement_model AND j.execution_state IN ('queued','running') AND j.settlement_state='pending')) THEN
        RAISE EXCEPTION 'attempt outside quoted placement' USING ERRCODE='OA092';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER verify_bound_attempt_location BEFORE INSERT OR UPDATE OF state ON worker_execution_attempts
    FOR EACH ROW WHEN (NEW.state IN ('offered','started')) EXECUTE FUNCTION verify_bound_attempt_location();

CREATE INDEX worker_recent_resolved_attempts ON worker_execution_attempts(node_id,created_at DESC,attempt_id DESC)
    INCLUDE(job_id,state) WHERE state IN ('closed','rejected');
CREATE INDEX queued_text_plan_deadlines ON quote_execution_plans(target_node_id,job_deadline);
CREATE INDEX queued_jobs_by_quote ON jobs(quote_id) WHERE execution_state='queued' AND settlement_state='pending';

-- Catch up if terminal job publication and attempt closure were observed in different snapshots.
-- The FK still fences a concurrent admission; no timer or elapsed lease is evidence of cleanup.
CREATE FUNCTION reconcile_text_locations_before_retag() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM live_text_job_locations pin WHERE pin.node_id=OLD.node_id
      AND EXISTS (SELECT 1 FROM jobs j WHERE j.job_id=pin.job_id AND j.execution_state IN ('succeeded','failed','cancelled'))
      AND NOT EXISTS (SELECT 1 FROM worker_execution_attempts a WHERE a.job_id=pin.job_id AND a.state IN ('offered','started','unknown'));
    RETURN NEW;
END $$;
CREATE TRIGGER reconcile_text_locations_before_retag BEFORE UPDATE OF region_id,environment ON nodes
    FOR EACH ROW WHEN ((OLD.region_id,OLD.environment) IS DISTINCT FROM (NEW.region_id,NEW.environment))
    EXECUTE FUNCTION reconcile_text_locations_before_retag();
