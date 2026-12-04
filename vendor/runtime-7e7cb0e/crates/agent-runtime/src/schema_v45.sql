CREATE TABLE agent_pause_receipts (
 run_id TEXT NOT NULL REFERENCES runtime_runs(run_id),pause_id TEXT NOT NULL,
 state TEXT NOT NULL CHECK(state IN ('requested','paused','resumed','ended')),
 end_reason TEXT,
 PRIMARY KEY(run_id,pause_id),
 CHECK((state!='ended' AND end_reason IS NULL) OR (state='ended' AND end_reason IN('completed','cancelled','limited','failed','recovery_required','authority_revoked')))
);
CREATE UNIQUE INDEX active_agent_pause ON agent_pause_receipts(run_id) WHERE state IN('requested','paused');
CREATE VIEW agent_pause_busy_effects AS
 SELECT run_id FROM runtime_invocations WHERE state IN('dispatched','unknown')
 UNION SELECT run_id FROM operations WHERE state IN('dispatching','unknown');
CREATE TRIGGER validate_agent_pause BEFORE INSERT ON agent_pause_receipts WHEN NEW.state NOT IN('requested','paused')
 OR NOT EXISTS(SELECT 1 FROM runs r JOIN runtime_runs rr USING(run_id) JOIN agent_thread_runs t USING(run_id)
 WHERE r.run_id=NEW.run_id AND r.active=1 AND substr(t.thread_id,1,7)='thread:' AND rr.phase IN('ready','model_pending','tools_pending','awaiting_user'))
 OR (NEW.state='paused' AND EXISTS(SELECT 1 FROM agent_pause_busy_effects WHERE run_id=NEW.run_id))
 BEGIN SELECT RAISE(ABORT,'invalid pause request'); END;
CREATE TRIGGER transition_agent_pause BEFORE UPDATE ON agent_pause_receipts WHEN
 OLD.run_id!=NEW.run_id OR OLD.pause_id!=NEW.pause_id OR OLD.state NOT IN('requested','paused')
 OR NOT ((NEW.state='ended') OR (OLD.state='requested' AND NEW.state='paused' AND NOT EXISTS(SELECT 1 FROM agent_pause_busy_effects WHERE run_id=NEW.run_id))
 OR (OLD.state='paused' AND NEW.state='resumed'))
 BEGIN SELECT RAISE(ABORT,'invalid pause transition'); END;
CREATE TRIGGER retain_agent_pause BEFORE DELETE ON agent_pause_receipts BEGIN SELECT RAISE(ABORT,'retained pause'); END;
CREATE TRIGGER publish_new_pause AFTER INSERT ON agent_pause_receipts BEGIN INSERT INTO events(run_id,kind) VALUES(NEW.run_id,'run.pause_'||NEW.state); END;
CREATE TRIGGER publish_pause_transition AFTER UPDATE ON agent_pause_receipts BEGIN INSERT INTO events(run_id,kind) VALUES(NEW.run_id,'run.pause_'||NEW.state); END;
CREATE TRIGGER pause_after_run_boundary AFTER UPDATE OF phase ON runtime_runs BEGIN
 UPDATE agent_pause_receipts SET state='ended',end_reason=NEW.phase WHERE run_id=NEW.run_id AND state IN('requested','paused')
 AND NEW.phase IN('completed','cancelled','limited','failed','recovery_required');
 UPDATE agent_pause_receipts SET state='paused' WHERE run_id=NEW.run_id AND state='requested'
 AND NEW.phase IN('ready','tools_pending','awaiting_user') AND NOT EXISTS(SELECT 1 FROM agent_pause_busy_effects WHERE run_id=NEW.run_id);
 END;
CREATE TRIGGER pause_after_effect_receipt AFTER UPDATE OF state ON operations WHEN NEW.state IN('succeeded','failed') BEGIN
 UPDATE agent_pause_receipts SET state='paused' WHERE run_id=NEW.run_id AND state='requested'
 AND NOT EXISTS(SELECT 1 FROM agent_pause_busy_effects WHERE run_id=NEW.run_id);
 END;
CREATE TRIGGER pause_on_revocation AFTER UPDATE OF active ON runs WHEN NEW.active=0 BEGIN
 UPDATE agent_pause_receipts SET state='ended',end_reason='authority_revoked' WHERE run_id=NEW.run_id AND state IN('requested','paused');
 END;
CREATE TRIGGER pause_model_barrier BEFORE INSERT ON runtime_invocations WHEN EXISTS(SELECT 1 FROM agent_pause_receipts p WHERE p.run_id=NEW.run_id AND p.state IN('requested','paused'))
 BEGIN SELECT RAISE(ABORT,'run dispatch paused'); END;
CREATE TRIGGER pause_effect_barrier BEFORE UPDATE OF state ON operations WHEN NEW.state='dispatching' AND EXISTS(SELECT 1 FROM agent_pause_receipts p WHERE p.run_id=NEW.run_id AND p.state IN('requested','paused'))
 BEGIN SELECT RAISE(ABORT,'run dispatch paused'); END;
PRAGMA user_version=45;
