-- The store-wide byte reservation still lasts until storage cleanup. These limits
-- govern write admissions, including every still-valid direct PUT authorization.
LOCK TABLE owners,users,nodes,artifacts,worker_output_uploads,artifact_transfers,artifact_s3_upload_grants IN SHARE ROW EXCLUSIVE MODE;

ALTER TABLE artifact_transfers
    ADD COLUMN admission_owner text REFERENCES owners(owner_id),
    ADD COLUMN requesting_user text REFERENCES users(user_id),
    ADD COLUMN admission_node text REFERENCES nodes(node_id),
    ADD COLUMN direct_until_unix bigint,
    ADD CHECK (num_nonnulls(requesting_user,admission_node)<=1);

UPDATE artifact_transfers t SET admission_owner=a.owner_id,
    admission_node=(SELECT w.node_id FROM worker_output_uploads w WHERE w.artifact_id=t.artifact_id),
    requesting_user=(SELECT g.requester_id FROM artifact_s3_upload_grants g WHERE g.transfer_id=t.transfer_id),
    direct_until_unix=(SELECT g.expires_unix FROM artifact_s3_upload_grants g WHERE g.transfer_id=t.transfer_id)
FROM artifacts a WHERE a.artifact_id=t.artifact_id;
ALTER TABLE artifact_transfers ALTER COLUMN admission_owner SET NOT NULL;

CREATE INDEX admission_writing_owner ON artifact_transfers(admission_owner) WHERE state='writing' AND admission_node IS NULL;
CREATE INDEX admission_writing_user ON artifact_transfers(requesting_user) WHERE state='writing';
CREATE INDEX admission_writing_node ON artifact_transfers(admission_node) WHERE state='writing';
CREATE INDEX admission_signed_owner ON artifact_transfers(admission_owner,direct_until_unix) WHERE direct_until_unix IS NOT NULL AND admission_node IS NULL;
CREATE INDEX admission_signed_user ON artifact_transfers(requesting_user,direct_until_unix) WHERE direct_until_unix IS NOT NULL;

CREATE TABLE artifact_upload_limits (
    owner_id text UNIQUE REFERENCES owners(owner_id) ON DELETE CASCADE,
    user_id text UNIQUE REFERENCES users(user_id) ON DELETE CASCADE,
    node_id text UNIQUE REFERENCES nodes(node_id) ON DELETE CASCADE,
    kind text GENERATED ALWAYS AS (CASE WHEN owner_id IS NOT NULL THEN 'owner' WHEN user_id IS NOT NULL THEN 'user' ELSE 'node' END) STORED,
    subject text GENERATED ALWAYS AS (coalesce(owner_id,user_id,node_id)) STORED,
    limit_override integer CHECK(limit_override BETWEEN 0 AND 1024),
    fence bigint NOT NULL DEFAULT 0 CHECK(fence>=0),
    CHECK(num_nonnulls(owner_id,user_id,node_id)=1),
    PRIMARY KEY(kind,subject)
);
INSERT INTO artifact_upload_limits(owner_id) SELECT owner_id FROM owners;
INSERT INTO artifact_upload_limits(user_id) SELECT user_id FROM users;
INSERT INTO artifact_upload_limits(node_id) SELECT node_id FROM nodes;

CREATE FUNCTION initialize_upload_limits() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    CASE TG_TABLE_NAME
      WHEN 'owners' THEN INSERT INTO artifact_upload_limits(owner_id) VALUES(NEW.owner_id);
      WHEN 'users' THEN INSERT INTO artifact_upload_limits(user_id) VALUES(NEW.user_id);
      WHEN 'nodes' THEN INSERT INTO artifact_upload_limits(node_id) VALUES(NEW.node_id);
    END CASE;
    RETURN NULL;
END $$;
CREATE TRIGGER initialize_owner_upload_limit AFTER INSERT ON owners FOR EACH ROW EXECUTE FUNCTION initialize_upload_limits();
CREATE TRIGGER initialize_user_upload_limit AFTER INSERT ON users FOR EACH ROW EXECUTE FUNCTION initialize_upload_limits();
CREATE TRIGGER initialize_node_upload_limit AFTER INSERT ON nodes FOR EACH ROW EXECUTE FUNCTION initialize_upload_limits();

-- An issued PUT is counted through its final UTC second, even after attachment.
CREATE VIEW outstanding_artifact_uploads AS
SELECT admission_owner,requesting_user,admission_node FROM artifact_transfers
WHERE state='writing' OR direct_until_unix>=floor(extract(epoch FROM statement_timestamp()))::bigint;
CREATE VIEW effective_artifact_upload_limits AS
SELECT kind,subject,coalesce(limit_override,CASE WHEN node_id IS NOT NULL THEN 2
       WHEN owner_id IS NOT NULL AND EXISTS(SELECT 1 FROM organizations o WHERE o.organization_id=l.owner_id) THEN 12 ELSE 4 END) AS writer_limit
FROM artifact_upload_limits l;

CREATE FUNCTION check_one_upload_limit(scope_kind text, scope_id text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE cap integer; used bigint;
BEGIN
    -- A real write fences even a concurrent repeatable-read/serializable transaction.
    UPDATE artifact_upload_limits SET fence=fence+1 WHERE kind=scope_kind AND subject=scope_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'no upload admission subject' USING ERRCODE='23514'; END IF;
    SELECT writer_limit INTO STRICT cap FROM effective_artifact_upload_limits WHERE kind=scope_kind AND subject=scope_id;
    IF scope_kind='owner' THEN
        SELECT count(*) INTO used FROM (SELECT 1 FROM outstanding_artifact_uploads WHERE admission_owner=scope_id AND admission_node IS NULL LIMIT cap) held;
    ELSIF scope_kind='user' THEN
        SELECT count(*) INTO used FROM (SELECT 1 FROM outstanding_artifact_uploads WHERE requesting_user=scope_id LIMIT cap) held;
    ELSE
        SELECT count(*) INTO used FROM (SELECT 1 FROM outstanding_artifact_uploads WHERE admission_node=scope_id LIMIT cap) held;
    END IF;
    IF used>=cap THEN RAISE EXCEPTION 'upload admission exhausted' USING ERRCODE='OA097'; END IF;
END $$;

CREATE FUNCTION admit_artifact_writer() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    SELECT a.owner_id,w.node_id INTO STRICT NEW.admission_owner,NEW.admission_node
        FROM artifacts a LEFT JOIN worker_output_uploads w USING(artifact_id) WHERE a.artifact_id=NEW.artifact_id;
    IF NEW.state<>'writing' OR NEW.direct_until_unix IS NOT NULL THEN RAISE EXCEPTION 'invalid transfer origin' USING ERRCODE='23514'; END IF;
    IF NEW.admission_node IS NOT NULL THEN
        IF NEW.requesting_user IS NOT NULL THEN RAISE EXCEPTION 'ambiguous upload authority' USING ERRCODE='23514'; END IF;
        PERFORM check_one_upload_limit('node',NEW.admission_node);
    ELSE
        IF NEW.requesting_user IS NULL THEN RAISE EXCEPTION 'authenticated upload writer required' USING ERRCODE='OA098'; END IF;
        PERFORM check_one_upload_limit('owner',NEW.admission_owner);
        PERFORM check_one_upload_limit('user',NEW.requesting_user);
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER admit_artifact_writer BEFORE INSERT ON artifact_transfers FOR EACH ROW EXECUTE FUNCTION admit_artifact_writer();

CREATE FUNCTION protect_upload_admission() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='DELETE' THEN
        IF OLD.state='writing' OR OLD.direct_until_unix>=floor(extract(epoch FROM clock_timestamp()))::bigint THEN
            RAISE EXCEPTION 'upload admission still live' USING ERRCODE='23514';
        END IF;
        RETURN OLD;
    END IF;
    IF (OLD.admission_owner,OLD.requesting_user,OLD.admission_node) IS DISTINCT FROM
        (NEW.admission_owner,NEW.requesting_user,NEW.admission_node) OR (OLD.state<>'writing' AND NEW.state='writing') THEN
        RAISE EXCEPTION 'immutable upload authority' USING ERRCODE='23514';
    END IF;
    IF NEW.direct_until_unix IS DISTINCT FROM OLD.direct_until_unix AND
        (OLD.direct_until_unix IS NOT NULL OR NEW.state<>'writing' OR NOT EXISTS(SELECT 1 FROM artifact_s3_upload_grants g
          WHERE g.transfer_id=NEW.transfer_id AND g.owner_id=NEW.admission_owner AND g.requester_id=NEW.requesting_user AND g.expires_unix=NEW.direct_until_unix)) THEN
        RAISE EXCEPTION 'invalid direct upload deadline' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER protect_upload_admission BEFORE UPDATE OR DELETE ON artifact_transfers FOR EACH ROW EXECUTE FUNCTION protect_upload_admission();

CREATE FUNCTION bind_direct_upload_admission() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE artifact_transfers SET direct_until_unix=NEW.expires_unix WHERE transfer_id=NEW.transfer_id AND
        state='writing' AND direct_until_unix IS NULL AND admission_owner=NEW.owner_id AND requesting_user=NEW.requester_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'no original upload admission' USING ERRCODE='23514'; END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER bind_direct_upload_admission AFTER INSERT ON artifact_s3_upload_grants FOR EACH ROW EXECUTE FUNCTION bind_direct_upload_admission();
