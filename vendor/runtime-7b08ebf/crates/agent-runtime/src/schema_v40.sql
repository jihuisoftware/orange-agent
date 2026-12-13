-- Private local Host automation consents. An issued consent is not an Occurrence or Run.
CREATE TABLE local_schedule_consents(
 grant_id TEXT PRIMARY KEY,
 schedule_id TEXT NOT NULL, owner TEXT NOT NULL,
 revision INTEGER NOT NULL CHECK(revision>0), prior_id TEXT REFERENCES local_schedule_consents(grant_id),
 workspace_id TEXT NOT NULL REFERENCES local_workspaces(workspace_id), workspace_version INTEGER NOT NULL CHECK(workspace_version>0),
 resource TEXT NOT NULL, environment TEXT NOT NULL, policy TEXT NOT NULL,
 model_version TEXT NOT NULL, skill_digest TEXT NOT NULL, skill_revision INTEGER NOT NULL CHECK(skill_revision>0),
 rule TEXT NOT NULL CHECK(json_valid(rule)), run_minutes INTEGER NOT NULL CHECK(run_minutes BETWEEN 1 AND 60),
 request_digest TEXT NOT NULL CHECK(length(request_digest)=64), input_digest TEXT NOT NULL CHECK(length(input_digest)=64),
 created_at INTEGER NOT NULL, expires_at INTEGER NOT NULL CHECK(expires_at>created_at AND expires_at-created_at<=7776000),
 retired_at INTEGER, reason TEXT CHECK(reason IN('owner_withdrawn','replaced','workspace_revoked','skill_changed','expired')),
 CHECK((retired_at IS NULL)=(reason IS NULL)),
 UNIQUE(owner,schedule_id,revision), UNIQUE(owner,schedule_id,grant_id)
);
CREATE TABLE local_schedule_heads(
 schedule_id TEXT PRIMARY KEY,owner TEXT NOT NULL,grant_id TEXT NOT NULL,
 FOREIGN KEY(owner,schedule_id,grant_id) REFERENCES local_schedule_consents(owner,schedule_id,grant_id)
);
CREATE TABLE local_schedule_inputs(
 grant_id TEXT PRIMARY KEY REFERENCES local_schedule_consents(grant_id),
 instruction TEXT NOT NULL CHECK(length(CAST(instruction AS BLOB)) BETWEEN 1 AND 65536)
);
CREATE INDEX local_schedule_owner ON local_schedule_consents(owner,expires_at) WHERE retired_at IS NULL;
CREATE VIEW local_active_schedule_grants AS
 SELECT h.owner,h.schedule_id,h.grant_id,c.expires_at FROM local_schedule_heads h JOIN local_schedule_consents c USING(grant_id)
 JOIN local_workspaces w ON w.workspace_id=c.workspace_id AND w.owner=c.owner AND w.active=1 AND w.version=c.workspace_version
 JOIN available_skill_versions k ON k.owner=c.owner AND k.package_id='orange.text-summary' AND k.digest=c.skill_digest AND k.revision=c.skill_revision AND k.enabled
 WHERE c.retired_at IS NULL;
CREATE TRIGGER guard_local_schedule_insert BEFORE INSERT ON local_schedule_consents WHEN
 NEW.retired_at IS NOT NULL OR NEW.created_at<=0
 OR NOT EXISTS(SELECT 1 FROM local_workspaces WHERE workspace_id=NEW.workspace_id AND owner=NEW.owner
     AND version=NEW.workspace_version AND active=1 AND resource_identity=NEW.resource AND environment=NEW.environment AND policy=NEW.policy)
 OR NOT EXISTS(SELECT 1 FROM available_skill_versions WHERE owner=NEW.owner AND package_id='orange.text-summary' AND digest=NEW.skill_digest AND enabled AND revision=NEW.skill_revision)
 OR (NEW.prior_id IS NULL AND (NEW.revision!=1 OR EXISTS(SELECT 1 FROM local_schedule_heads WHERE schedule_id=NEW.schedule_id)))
 OR (NEW.prior_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM local_schedule_heads h JOIN local_schedule_consents old USING(grant_id)
       WHERE h.schedule_id=NEW.schedule_id AND h.owner=NEW.owner AND h.grant_id=NEW.prior_id AND old.revision=NEW.revision-1))
 OR (SELECT count(*) FROM local_active_schedule_grants WHERE owner=NEW.owner AND schedule_id<>NEW.schedule_id AND expires_at>NEW.created_at)>=20
BEGIN SELECT RAISE(ABORT,'local schedule authority or limit changed'); END;
CREATE TRIGGER retain_local_schedule BEFORE DELETE ON local_schedule_consents BEGIN SELECT RAISE(ABORT,'retained schedule receipt'); END;
CREATE TRIGGER guard_local_schedule_retirement BEFORE UPDATE ON local_schedule_consents WHEN
 OLD.retired_at IS NOT NULL OR NEW.retired_at IS NULL OR NEW.reason IS NULL OR
 (NEW.grant_id,NEW.schedule_id,NEW.owner,NEW.revision,NEW.prior_id,NEW.workspace_id,NEW.workspace_version,NEW.resource,NEW.environment,NEW.policy,
  NEW.model_version,NEW.skill_digest,NEW.skill_revision,NEW.rule,NEW.run_minutes,NEW.request_digest,NEW.input_digest,NEW.created_at,NEW.expires_at)
 IS NOT (OLD.grant_id,OLD.schedule_id,OLD.owner,OLD.revision,OLD.prior_id,OLD.workspace_id,OLD.workspace_version,OLD.resource,OLD.environment,OLD.policy,
  OLD.model_version,OLD.skill_digest,OLD.skill_revision,OLD.rule,OLD.run_minutes,OLD.request_digest,OLD.input_digest,OLD.created_at,OLD.expires_at)
BEGIN SELECT RAISE(ABORT,'immutable local schedule consent'); END;
CREATE TRIGGER local_schedule_head AFTER INSERT ON local_schedule_consents
BEGIN
 UPDATE local_schedule_consents SET retired_at=NEW.created_at,reason='replaced' WHERE grant_id=NEW.prior_id AND retired_at IS NULL;
 INSERT INTO local_schedule_heads(schedule_id,owner,grant_id) VALUES(NEW.schedule_id,NEW.owner,NEW.grant_id)
 ON CONFLICT(schedule_id) DO UPDATE SET grant_id=excluded.grant_id
 WHERE owner=NEW.owner AND grant_id=NEW.prior_id;
 SELECT CASE WHEN changes()<>1 THEN RAISE(ABORT,'local schedule head changed') END;
END;
CREATE TRIGGER local_schedule_scrub AFTER UPDATE OF retired_at ON local_schedule_consents
BEGIN DELETE FROM local_schedule_inputs WHERE grant_id=NEW.grant_id; END;
CREATE TRIGGER guard_local_schedule_input BEFORE INSERT ON local_schedule_inputs WHEN NOT EXISTS(
 SELECT 1 FROM local_schedule_heads h JOIN local_schedule_consents c USING(grant_id) WHERE h.grant_id=NEW.grant_id AND c.retired_at IS NULL)
BEGIN SELECT RAISE(ABORT,'schedule consent retired'); END;
CREATE TRIGGER retain_live_schedule_input BEFORE DELETE ON local_schedule_inputs WHEN EXISTS(
 SELECT 1 FROM local_schedule_consents WHERE grant_id=OLD.grant_id AND retired_at IS NULL)
BEGIN SELECT RAISE(ABORT,'live schedule input retained'); END;
CREATE TRIGGER fixed_local_schedule_input BEFORE UPDATE ON local_schedule_inputs BEGIN SELECT RAISE(ABORT,'immutable schedule input'); END;
CREATE TRIGGER revoke_workspace_schedules AFTER UPDATE OF active,version ON local_workspaces
WHEN OLD.active=1 AND (NEW.active=0 OR OLD.version<>NEW.version)
BEGIN UPDATE local_schedule_consents SET retired_at=unixepoch(),reason='workspace_revoked' WHERE workspace_id=OLD.workspace_id AND retired_at IS NULL; END;
CREATE TRIGGER guard_local_schedule_head_change BEFORE UPDATE ON local_schedule_heads WHEN
 NEW.schedule_id!=OLD.schedule_id OR NEW.owner!=OLD.owner OR NOT EXISTS(SELECT 1 FROM local_schedule_consents c WHERE c.owner=OLD.owner AND c.schedule_id=OLD.schedule_id AND c.grant_id=NEW.grant_id AND c.prior_id=OLD.grant_id)
BEGIN SELECT RAISE(ABORT,'invalid local schedule replacement'); END;
CREATE TRIGGER retain_local_schedule_head BEFORE DELETE ON local_schedule_heads BEGIN SELECT RAISE(ABORT,'retained local schedule'); END;
CREATE TRIGGER change_skill_schedules AFTER UPDATE ON owner_skills WHEN OLD.package_id='orange.text-summary'
 AND (OLD.revision<>NEW.revision OR NEW.enabled=0 OR OLD.digest<>NEW.digest)
BEGIN UPDATE local_schedule_consents SET retired_at=unixepoch(),reason='skill_changed' WHERE owner=OLD.owner AND skill_digest=OLD.digest AND skill_revision=OLD.revision AND retired_at IS NULL; END;
CREATE TRIGGER remove_skill_schedules AFTER DELETE ON owner_skills WHEN OLD.package_id='orange.text-summary'
BEGIN UPDATE local_schedule_consents SET retired_at=unixepoch(),reason='skill_changed' WHERE owner=OLD.owner AND skill_digest=OLD.digest AND skill_revision=OLD.revision AND retired_at IS NULL; END;
CREATE TABLE local_schedule_clock(singleton INTEGER PRIMARY KEY CHECK(singleton=1),seen INTEGER NOT NULL CHECK(seen>=0));
INSERT INTO local_schedule_clock VALUES(1,0);
CREATE TRIGGER protect_local_schedule_clock BEFORE UPDATE ON local_schedule_clock WHEN NEW.singleton!=OLD.singleton OR NEW.seen<OLD.seen
BEGIN SELECT RAISE(ABORT,'schedule clock cannot regress'); END;
CREATE TRIGGER retain_local_schedule_clock BEFORE DELETE ON local_schedule_clock BEGIN SELECT RAISE(ABORT,'retained schedule clock'); END;
PRAGMA user_version=40;
