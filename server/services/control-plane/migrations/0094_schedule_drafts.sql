-- Drafts do not authorize execution. Enabling a schedule requires separate host and grant admission.
CREATE TABLE agent_schedule_drafts (
    owner_id text NOT NULL REFERENCES owners(owner_id),
    schedule_id uuid NOT NULL,
    creator_id text NOT NULL REFERENCES users(user_id),
    revision bigint NOT NULL CHECK (revision>0),
    state text NOT NULL CHECK (state IN ('draft','cancelled')),
    spec jsonb NOT NULL CHECK (jsonb_typeof(spec)='object' AND octet_length(spec::text)<=16384),
    organization_policy bigint,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY(owner_id,schedule_id),
    UNIQUE(owner_id,schedule_id,creator_id)
);
CREATE INDEX schedule_creator_page ON agent_schedule_drafts(owner_id,creator_id,schedule_id);

CREATE TABLE agent_schedule_draft_receipts (
    owner_id text NOT NULL,
    user_id text NOT NULL,
    request_key text NOT NULL,
    digest text NOT NULL CHECK(digest ~ '^[0-9a-f]{64}$'),
    schedule_id uuid NOT NULL,
    applied_revision bigint NOT NULL CHECK(applied_revision>0),
    applied_state text NOT NULL CHECK(applied_state IN ('draft','cancelled')),
    PRIMARY KEY(owner_id,user_id,request_key),
    FOREIGN KEY(owner_id,schedule_id,user_id) REFERENCES agent_schedule_drafts(owner_id,schedule_id,creator_id)
);
CREATE TRIGGER immutable_schedule_draft_receipt BEFORE UPDATE OR DELETE ON agent_schedule_draft_receipts
FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE FUNCTION protect_schedule_draft_revision() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='DELETE' OR OLD.state='cancelled' OR NEW.revision<>OLD.revision+1 OR
       (NEW.owner_id,NEW.schedule_id,NEW.creator_id,NEW.created_at) IS DISTINCT FROM (OLD.owner_id,OLD.schedule_id,OLD.creator_id,OLD.created_at)
       OR (NEW.state='cancelled' AND NEW.spec IS DISTINCT FROM OLD.spec) THEN
        RAISE EXCEPTION 'invalid schedule draft transition' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER protect_schedule_draft_revision BEFORE UPDATE OR DELETE ON agent_schedule_drafts
FOR EACH ROW EXECUTE FUNCTION protect_schedule_draft_revision();

CREATE FUNCTION verify_initial_schedule_draft() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.revision<>1 OR NEW.state<>'draft' THEN RAISE EXCEPTION 'invalid draft origin' USING ERRCODE='23514'; END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER verify_initial_schedule_draft AFTER INSERT ON agent_schedule_drafts
FOR EACH ROW EXECUTE FUNCTION verify_initial_schedule_draft();

CREATE FUNCTION verify_schedule_receipt() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS(SELECT 1 FROM agent_schedule_drafts d WHERE d.owner_id=NEW.owner_id AND d.schedule_id=NEW.schedule_id
        AND d.creator_id=NEW.user_id AND d.revision=NEW.applied_revision AND d.state=NEW.applied_state FOR SHARE) THEN
        RAISE EXCEPTION 'draft receipt does not match current revision' USING ERRCODE='23514';
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER verify_schedule_receipt AFTER INSERT ON agent_schedule_draft_receipts
FOR EACH ROW EXECUTE FUNCTION verify_schedule_receipt();
