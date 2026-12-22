-- No migration backfill: a v40 consent requires a separate, explicit activation before any local Run.
CREATE TABLE local_schedule_activations(
 activation_id TEXT PRIMARY KEY, grant_id TEXT NOT NULL UNIQUE REFERENCES local_schedule_consents(grant_id),
 model_key TEXT NOT NULL CHECK(length(model_key)=70 AND substr(model_key,1,6)='local-' AND substr(model_key,7) NOT GLOB '*[^0-9a-f]*'), activated_at INTEGER NOT NULL, watermark INTEGER NOT NULL CHECK(watermark>=activated_at)
);
CREATE TABLE local_schedule_occurrences(
 occurrence_id TEXT PRIMARY KEY CHECK(length(occurrence_id)=64 AND occurrence_id NOT GLOB '*[^0-9a-f]*'),activation_id TEXT NOT NULL REFERENCES local_schedule_activations(activation_id),
 owner TEXT NOT NULL,schedule_id TEXT NOT NULL,scheduled_utc TEXT NOT NULL,scheduled_unix INTEGER NOT NULL,
 claimed_at INTEGER NOT NULL,run_id TEXT UNIQUE REFERENCES runtime_runs(run_id),skip_reason TEXT,
 CHECK((run_id IS NOT NULL AND skip_reason IS NULL) OR (run_id IS NULL AND skip_reason IS NOT NULL AND skip_reason IN('manual_priority','auto_in_flight'))),
 UNIQUE(owner,schedule_id,scheduled_utc)
);
CREATE INDEX local_schedule_occurrence_owner ON local_schedule_occurrences(owner,activation_id,scheduled_unix);
CREATE INDEX local_schedule_linked_events ON events(run_id) WHERE kind='run.schedule_linked';
CREATE VIEW local_schedule_in_flight AS
 SELECT o.owner,o.activation_id,o.occurrence_id,o.run_id FROM local_schedule_occurrences o JOIN runtime_runs rr ON rr.run_id=o.run_id JOIN runs r ON r.run_id=rr.run_id
 WHERE (r.active=1 AND rr.phase IN('ready','model_pending','tools_pending','awaiting_user','recovery_required'))
 OR EXISTS(SELECT 1 FROM runtime_invocations i WHERE i.run_id=o.run_id AND i.state IN('dispatched','unknown'))
 OR EXISTS(SELECT 1 FROM operations op WHERE op.run_id=o.run_id AND op.state IN('dispatching','unknown'));

CREATE VIEW local_schedule_manual_priority AS
 SELECT r.owner,rr.run_id FROM runtime_runs rr JOIN runs r USING(run_id)
 WHERE NOT EXISTS(SELECT 1 FROM local_schedule_occurrences o WHERE o.run_id=rr.run_id) AND (
   (r.active=1 AND rr.phase IN('ready','model_pending','tools_pending','awaiting_user','recovery_required')
    AND json_extract(rr.config,'$.deadline_unix')>max(unixepoch(),(SELECT seen FROM local_schedule_clock WHERE singleton=1)))
   OR EXISTS(SELECT 1 FROM runtime_invocations i WHERE i.run_id=rr.run_id AND i.state IN('dispatched','unknown'))
   OR EXISTS(SELECT 1 FROM operations op WHERE op.run_id=rr.run_id AND op.state IN('dispatching','unknown'))
 );

CREATE TRIGGER guard_local_schedule_activation BEFORE INSERT ON local_schedule_activations WHEN
 NEW.activated_at<>NEW.watermark OR NEW.activated_at<>(SELECT seen FROM local_schedule_clock WHERE singleton=1) OR NOT EXISTS(
 SELECT 1 FROM local_active_schedule_grants c WHERE c.grant_id=NEW.grant_id AND c.expires_at>max(NEW.activated_at,unixepoch()))
BEGIN SELECT RAISE(ABORT,'inactive local schedule consent'); END;
CREATE TRIGGER keep_local_schedule_activation BEFORE DELETE ON local_schedule_activations BEGIN SELECT RAISE(ABORT,'retained schedule activation'); END;
CREATE TRIGGER advance_local_schedule_watermark BEFORE UPDATE ON local_schedule_activations WHEN
 (OLD.activation_id,OLD.grant_id,OLD.model_key,OLD.activated_at)<>(NEW.activation_id,NEW.grant_id,NEW.model_key,NEW.activated_at)
 OR NEW.watermark<=OLD.watermark OR NOT EXISTS(SELECT 1 FROM local_schedule_occurrences WHERE activation_id=OLD.activation_id AND scheduled_unix=NEW.watermark)
BEGIN SELECT RAISE(ABORT,'invalid schedule watermark'); END;

CREATE TRIGGER validate_local_occurrence BEFORE INSERT ON local_schedule_occurrences WHEN
 NEW.scheduled_utc IS NOT strftime('%Y-%m-%dT%H:%M:%SZ',NEW.scheduled_unix,'unixepoch') OR NEW.claimed_at<NEW.scheduled_unix OR NEW.claimed_at-NEW.scheduled_unix>3600 OR NOT EXISTS(
 SELECT 1 FROM local_schedule_activations a JOIN local_active_schedule_grants c USING(grant_id)
 WHERE a.activation_id=NEW.activation_id AND c.owner=NEW.owner AND c.schedule_id=NEW.schedule_id AND c.expires_at>max(NEW.claimed_at,unixepoch())
 AND a.watermark<NEW.scheduled_unix AND NEW.claimed_at=(SELECT seen FROM local_schedule_clock WHERE singleton=1))
 OR (NEW.skip_reason='manual_priority' AND NOT EXISTS(SELECT 1 FROM local_schedule_manual_priority WHERE owner=NEW.owner))
 OR (NEW.skip_reason='auto_in_flight' AND (EXISTS(SELECT 1 FROM local_schedule_manual_priority WHERE owner=NEW.owner)
     OR NOT EXISTS(SELECT 1 FROM local_schedule_in_flight WHERE owner=NEW.owner)))
 OR (NEW.run_id IS NOT NULL AND NEW.run_id<>('auto-'||NEW.occurrence_id))
 OR (NEW.run_id IS NOT NULL AND (
 EXISTS(SELECT 1 FROM local_schedule_in_flight WHERE owner=NEW.owner)
 OR EXISTS(SELECT 1 FROM local_schedule_manual_priority WHERE owner=NEW.owner AND run_id<>NEW.run_id)
 OR NOT EXISTS(SELECT 1 FROM runtime_runs rr JOIN runs r USING(run_id) JOIN runtime_workspace_roots w USING(run_id)
 JOIN runtime_skill_bindings skill USING(run_id) JOIN local_schedule_activations a ON a.activation_id=NEW.activation_id
 JOIN local_schedule_consents c ON c.grant_id=a.grant_id WHERE rr.run_id=NEW.run_id AND r.owner=NEW.owner AND r.active=1 AND rr.phase='ready' AND rr.steps=0 AND rr.invocations=0
 AND w.workspace_id=c.workspace_id AND w.consent_version=c.workspace_version AND r.policy=c.policy AND rr.environment=c.environment AND skill.digest=c.skill_digest
 AND json_extract(rr.config,'$.model_version')=c.model_version AND json_extract(rr.config,'$.max_steps')=1 AND json_extract(rr.config,'$.max_invocations')=1
 AND json_extract(rr.config,'$.deadline_unix')=min(c.expires_at,NEW.claimed_at+c.run_minutes*60))))
BEGIN SELECT RAISE(ABORT,'schedule occurrence lost authority'); END;
CREATE TRIGGER store_local_occurrence_watermark AFTER INSERT ON local_schedule_occurrences BEGIN
 UPDATE local_schedule_activations SET watermark=NEW.scheduled_unix WHERE activation_id=NEW.activation_id AND watermark<NEW.scheduled_unix;
 SELECT CASE WHEN changes()<>1 THEN RAISE(ABORT,'stale occurrence') END;
END;
CREATE TRIGGER immutable_local_occurrence BEFORE UPDATE ON local_schedule_occurrences BEGIN SELECT RAISE(ABORT,'immutable local occurrence'); END;
CREATE TRIGGER retain_local_occurrence BEFORE DELETE ON local_schedule_occurrences BEGIN SELECT RAISE(ABORT,'retained local occurrence'); END;

CREATE TRIGGER fence_retired_schedule_runs AFTER UPDATE OF retired_at ON local_schedule_consents WHEN NEW.retired_at IS NOT NULL
BEGIN
 UPDATE runtime_invocations SET state='unknown' WHERE state='dispatched' AND run_id IN(SELECT o.run_id FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id) WHERE a.grant_id=NEW.grant_id);
 UPDATE operations SET state='unknown' WHERE state='dispatching' AND run_id IN(SELECT o.run_id FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id) WHERE a.grant_id=NEW.grant_id);
 INSERT INTO events(run_id,kind) SELECT o.run_id,'run.schedule_fenced' FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id)
 JOIN runtime_runs rr ON rr.run_id=o.run_id JOIN runs r ON r.run_id=rr.run_id WHERE a.grant_id=NEW.grant_id AND r.active=1 AND rr.phase IN('ready','model_pending','tools_pending','awaiting_user','recovery_required');
 UPDATE runs SET active=0 WHERE run_id IN(SELECT o.run_id FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id) JOIN runtime_runs rr ON rr.run_id=o.run_id WHERE a.grant_id=NEW.grant_id AND rr.phase IN('ready','model_pending','tools_pending','awaiting_user','recovery_required'));
 UPDATE runtime_runs SET phase='cancelled',failure='schedule_grant_retired' WHERE phase IN('ready','model_pending','tools_pending','awaiting_user','recovery_required') AND run_id IN(SELECT o.run_id FROM local_schedule_occurrences o JOIN local_schedule_activations a USING(activation_id) WHERE a.grant_id=NEW.grant_id);
END;
PRAGMA user_version=41;
