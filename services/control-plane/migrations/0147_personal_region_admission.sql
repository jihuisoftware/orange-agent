-- All personal orders and balances remain on one PostgreSQL writer. This is
-- a regional admission fence, not replica promotion or a health detector.
CREATE TABLE personal_regions (
    region_id text PRIMARY KEY CHECK(region_id IN ('us','jp','cn','hk')),
    epoch bigint NOT NULL DEFAULT 1 CHECK(epoch>0),
    accepting boolean NOT NULL DEFAULT true
);
INSERT INTO personal_regions(region_id) VALUES ('us'),('jp'),('cn'),('hk');

CREATE FUNCTION advance_personal_region() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='DELETE' OR NEW.region_id<>OLD.region_id OR NEW.epoch<>OLD.epoch
       OR NEW.accepting=OLD.accepting THEN
        RAISE EXCEPTION 'invalid personal region transition' USING ERRCODE='OP501';
    END IF;
    NEW.epoch:=OLD.epoch+1;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_region_transition BEFORE UPDATE OR DELETE ON personal_regions
    FOR EACH ROW EXECUTE FUNCTION advance_personal_region();

-- Existing local trials start in generation one. All new selected offers
-- include the observed regional generation in their opaque consent digest.
ALTER TABLE personal_text_reviews ADD COLUMN region_epoch bigint DEFAULT 1 CHECK(region_epoch>0);
ALTER TABLE personal_text_reviews ALTER COLUMN region_epoch DROP DEFAULT;
CREATE FUNCTION guard_personal_region_review() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE observed bigint;
BEGIN
    IF NOT EXISTS(SELECT FROM personal_trial) THEN RETURN NEW; END IF;
    SELECT g.epoch INTO observed FROM quote_execution_plans p
        JOIN personal_regions g ON g.region_id=p.placement_region
        WHERE p.quote_id=NEW.quote_id AND g.accepting FOR SHARE OF g;
    IF NOT FOUND OR (NEW.offer_id IS NOT NULL AND NEW.region_epoch IS DISTINCT FROM observed) THEN
        RAISE EXCEPTION 'personal review route unavailable' USING ERRCODE='OP501';
    END IF;
    NEW.region_epoch:=observed;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_region_review BEFORE INSERT ON personal_text_reviews
    FOR EACH ROW EXECUTE FUNCTION guard_personal_region_review();

-- Serialize admission and new worker permissions against regional changes.
-- A pause never releases an unresolved lease, creates a replacement order,
-- rewrites an existing charge, or prevents cleanup of the original job.
CREATE FUNCTION personal_region_permits(q text) RETURNS boolean LANGUAGE plpgsql VOLATILE AS $$
BEGIN
    PERFORM 1 FROM personal_text_reviews r
        JOIN quote_execution_plans p USING(quote_id)
        JOIN personal_regions g ON g.region_id=p.placement_region
        WHERE r.quote_id=q AND g.accepting AND g.epoch=r.region_epoch FOR SHARE OF g;
    RETURN FOUND;
END $$;
CREATE FUNCTION guard_personal_region_hold() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT personal_region_permits(NEW.quote_id) THEN
        RAISE EXCEPTION 'personal admission route unavailable' USING ERRCODE='OP501';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_region_hold BEFORE INSERT ON personal_trial_holds
    FOR EACH ROW EXECUTE FUNCTION guard_personal_region_hold();

CREATE OR REPLACE FUNCTION personal_trial_dispatch(p_job text,p_node text) RETURNS boolean LANGUAGE sql VOLATILE AS $$
    SELECT NOT EXISTS(SELECT FROM personal_trial) OR EXISTS(
        SELECT FROM personal_trial_holds h JOIN jobs j USING(job_id)
        JOIN personal_text_reviews r ON r.quote_id=h.quote_id
        WHERE h.job_id=p_job AND h.charge IS NULL AND personal_region_permits(h.quote_id)
        AND CASE WHEN r.offer_id IS NULL THEN personal_invitation_live(h.invite_id,j.owner_id,p_node)
            ELSE EXISTS(SELECT FROM personal_selected_slots WHERE node_id=p_node AND job_id=p_job)
             AND personal_selection_live(r,j.owner_id,p_node) END)
$$;
CREATE INDEX personal_region_supply ON nodes(region_id,node_id) WHERE environment='dev' AND state='online';
CREATE INDEX personal_region_grants ON personal_invites(buyer,node_id) WHERE listing_id IS NULL AND revoked_at IS NULL;
CREATE INDEX personal_region_listings ON personal_listings(node_id) WHERE stopped IS NULL;
