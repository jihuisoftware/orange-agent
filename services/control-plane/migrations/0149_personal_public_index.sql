-- Transactional, per-region change streams. A sequence alone could publish
-- a later commit first. Only listing visibility changes take the head lock.
CREATE TABLE personal_public_heads (
    region_id text PRIMARY KEY REFERENCES personal_regions,
    stream uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    revision bigint NOT NULL DEFAULT 0 CHECK (revision >= 0),
    tip uuid NOT NULL DEFAULT gen_random_uuid()
);
INSERT INTO personal_public_heads(region_id) SELECT region_id FROM personal_regions;
UPDATE personal_public_heads SET tip=stream;
CREATE TABLE personal_public_events (
    region_id text NOT NULL REFERENCES personal_public_heads,
    revision bigint NOT NULL CHECK (revision>0),
    tip uuid NOT NULL,
    listing_id uuid NOT NULL REFERENCES personal_listings,
    PRIMARY KEY(region_id,revision)
);
CREATE TRIGGER immutable_public_event BEFORE UPDATE OR DELETE ON personal_public_events
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

CREATE FUNCTION publish_personal_listing(area text, origin uuid) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    WITH advanced AS (
        UPDATE personal_public_heads SET revision=revision+1, tip=gen_random_uuid()
         WHERE region_id=area RETURNING region_id,revision,tip
    )
    INSERT INTO personal_public_events SELECT region_id,revision,tip,origin FROM advanced;
END $$;

CREATE FUNCTION personal_listing_change() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE area text;
BEGIN
    IF TG_OP='INSERT' OR NEW.stopped IS DISTINCT FROM OLD.stopped THEN
        SELECT region_id INTO STRICT area FROM nodes WHERE node_id=NEW.node_id FOR SHARE;
        PERFORM publish_personal_listing(area,NEW.listing_id);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER publish_listing AFTER INSERT OR UPDATE OF stopped ON personal_listings
    FOR EACH ROW EXECUTE FUNCTION personal_listing_change();

-- A changed destination requires fresh supplier consent. Remove the old
-- posting while the previous region is still visible to the listing trigger.
CREATE FUNCTION retire_moved_personal_listing() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE personal_listings SET stopped=clock_timestamp()
        WHERE node_id=OLD.node_id AND stopped IS NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER retire_moved_listing BEFORE UPDATE OF region_id,owner_id,environment ON nodes
    FOR EACH ROW WHEN ((OLD.region_id,OLD.owner_id,OLD.environment)
        IS DISTINCT FROM (NEW.region_id,NEW.owner_id,NEW.environment))
    EXECUTE FUNCTION retire_moved_personal_listing();

SELECT publish_personal_listing(n.region_id,l.listing_id)
    FROM personal_listings l JOIN nodes n USING(node_id) WHERE l.stopped IS NULL;
