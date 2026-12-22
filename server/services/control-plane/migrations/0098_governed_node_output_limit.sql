-- Keep an approval target revision independent of ordinary output admission fences.
LOCK TABLE nodes,artifact_upload_limits IN SHARE ROW EXCLUSIVE MODE;
CREATE TABLE node_output_policy_versions(
    node_id text PRIMARY KEY REFERENCES nodes(node_id) ON DELETE CASCADE,
    revision bigint NOT NULL DEFAULT 1 CHECK(revision>0)
);
INSERT INTO node_output_policy_versions(node_id) SELECT node_id FROM nodes;
CREATE FUNCTION initialize_node_output_policy_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO node_output_policy_versions(node_id) VALUES(NEW.node_id); RETURN NULL; END $$;
CREATE TRIGGER initialize_node_output_policy_version AFTER INSERT ON nodes
FOR EACH ROW EXECUTE FUNCTION initialize_node_output_policy_version();
CREATE FUNCTION advance_node_output_policy_version() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    UPDATE node_output_policy_versions SET revision=revision+1 WHERE node_id=NEW.node_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'missing node output policy revision' USING ERRCODE='23514'; END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER revise_node_output_policy AFTER UPDATE OF limit_override ON artifact_upload_limits
FOR EACH ROW WHEN (NEW.node_id IS NOT NULL AND OLD.limit_override IS DISTINCT FROM NEW.limit_override)
EXECUTE FUNCTION advance_node_output_policy_version();
CREATE TRIGGER revise_node_output_policy_scope AFTER UPDATE OF owner_id,region_id,environment ON nodes
FOR EACH ROW WHEN ((OLD.owner_id,OLD.region_id,OLD.environment) IS DISTINCT FROM (NEW.owner_id,NEW.region_id,NEW.environment))
EXECUTE FUNCTION advance_node_output_policy_version();

CREATE TABLE node_output_policy_changes(
    action_id text PRIMARY KEY REFERENCES admin_actions(action_id),
    node_id text NOT NULL REFERENCES nodes(node_id),
    old_override integer CHECK(old_override BETWEEN 0 AND 1024),
    new_override integer CHECK(new_override BETWEEN 0 AND 1024),
    prior_revision bigint NOT NULL CHECK(prior_revision>0),
    applied_revision bigint NOT NULL CHECK(applied_revision=prior_revision+1),
    maker_id text NOT NULL REFERENCES admin_principals(principal_id),
    checker_id text NOT NULL REFERENCES admin_principals(principal_id),
    CHECK(maker_id<>checker_id AND old_override IS DISTINCT FROM new_override),
    UNIQUE(node_id,applied_revision)
);
CREATE TRIGGER immutable_node_output_policy_change BEFORE UPDATE OR DELETE ON node_output_policy_changes
FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE FUNCTION verify_node_output_policy_change() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE change jsonb;
BEGIN
    change:=CASE WHEN NEW.new_override IS NULL THEN '{"mode":"default"}'::jsonb
        ELSE jsonb_build_object('mode','set','limit',NEW.new_override) END;
    IF NOT EXISTS(SELECT 1 FROM admin_actions a JOIN nodes n ON n.node_id=NEW.node_id
        JOIN node_output_policy_versions v USING(node_id) JOIN artifact_upload_limits l ON l.node_id=n.node_id
        WHERE a.action_id=NEW.action_id AND a.action_type='node.output_limit' AND a.document->>'state'='ready'
        AND a.environment=n.environment AND ((a.scope_kind='platform' AND a.scope_id='platform') OR
           (a.scope_kind='region' AND a.scope_id=n.region_id) OR (a.scope_kind='tenant' AND a.scope_id=n.owner_id) OR
           (a.scope_kind='resource' AND a.scope_id=n.node_id))
        AND a.document->>'requested_by'=NEW.maker_id AND a.document->>'approval_policy'='maker_checker'
        AND a.document->>'policy_version'='node-output-limit-v1' AND jsonb_array_length(a.document->'approvals')=1
        AND a.document#>>'{approvals,0,decision}'='approve' AND a.document#>>'{approvals,0,approver_id}'=NEW.checker_id
        AND a.document#>>'{approvals,0,payload_digest}'=a.document->>'payload_digest'
        AND a.document#>>'{approvals,0,policy_version}'=a.document->>'policy_version'
        AND a.document#>>'{request,target_version}'=('output-limit-v'||NEW.prior_revision||'-'||coalesce(NEW.old_override::text,'default'))
        AND a.document#>'{request,payload}'=jsonb_build_object('node_id',NEW.node_id,'change',change)
        AND EXISTS(SELECT 1 FROM admin_role_witnesses w WHERE w.action_id=a.action_id AND w.phase='maker' AND w.principal_id=NEW.maker_id)
        AND EXISTS(SELECT 1 FROM admin_role_witnesses w WHERE w.action_id=a.action_id AND w.phase='checker' AND w.principal_id=NEW.checker_id)
        AND v.revision=NEW.applied_revision AND l.limit_override IS NOT DISTINCT FROM NEW.new_override) THEN
        RAISE EXCEPTION 'invalid approved node output policy receipt' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER verify_node_output_policy_change BEFORE INSERT ON node_output_policy_changes
FOR EACH ROW EXECUTE FUNCTION verify_node_output_policy_change();
