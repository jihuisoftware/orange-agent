-- GCRA theoretical arrival time per durable admission subject, in database microseconds.
-- A fresh or idle user can open 30 intents. A team has a shared burst of 120.
ALTER TABLE artifact_upload_limits ADD COLUMN intent_arrival_us bigint NOT NULL DEFAULT 0
    CHECK(intent_arrival_us>=0 AND (node_id IS NULL OR intent_arrival_us=0));

CREATE FUNCTION consume_upload_intent(scope_kind text,scope_id text,at_us bigint,spacing bigint,burst integer)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    UPDATE artifact_upload_limits SET intent_arrival_us=greatest(intent_arrival_us,at_us)+spacing
      WHERE kind=scope_kind AND subject=scope_id AND intent_arrival_us<=at_us+spacing*(burst-1);
    IF NOT FOUND THEN
        IF NOT EXISTS(SELECT 1 FROM artifact_upload_limits WHERE kind=scope_kind AND subject=scope_id) THEN
            RAISE EXCEPTION 'missing upload intent subject' USING ERRCODE='23514';
        END IF;
        RAISE EXCEPTION 'upload intent creation rate exceeded' USING ERRCODE='OA099';
    END IF;
END $$;

CREATE FUNCTION rate_new_upload_intent() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    creator text;
    team boolean;
    at_us bigint;
BEGIN
    -- A verified Worker writes its immutable job/output binding later in the same transaction.
    IF EXISTS(SELECT 1 FROM worker_output_uploads WHERE artifact_id=NEW.artifact_id AND upload_id=NEW.upload_id) THEN
        RETURN NULL;
    END IF;
    SELECT a.creator_id,EXISTS(SELECT 1 FROM organizations WHERE organization_id=a.owner_id)
      INTO STRICT creator,team FROM artifacts a WHERE a.artifact_id=NEW.artifact_id AND a.owner_id=NEW.owner_id;
    at_us:=floor(extract(epoch FROM clock_timestamp())*1000000)::bigint;
    -- Every transaction takes owner first, then user. Denial rolls both debits back.
    PERFORM consume_upload_intent('owner',NEW.owner_id,at_us,CASE WHEN team THEN 500000 ELSE 2000000 END,
        CASE WHEN team THEN 120 ELSE 30 END);
    PERFORM consume_upload_intent('user',creator,at_us,2000000,30);
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER rate_new_upload_intent AFTER INSERT ON artifact_uploads
DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION rate_new_upload_intent();
