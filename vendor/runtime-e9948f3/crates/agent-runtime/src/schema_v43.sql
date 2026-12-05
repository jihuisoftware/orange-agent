CREATE TABLE agent_input_host (
 singleton INTEGER PRIMARY KEY CHECK(singleton=1),
 writer_nonce TEXT NOT NULL CHECK(length(writer_nonce)=32)
);
INSERT INTO agent_input_host VALUES(1,lower(hex(randomblob(16))));
CREATE TABLE agent_run_inputs (
 seq INTEGER PRIMARY KEY,
 run_id TEXT NOT NULL REFERENCES runtime_runs(run_id),
 owner TEXT NOT NULL,
 thread_id TEXT NOT NULL,
 input_id TEXT NOT NULL,
 content_digest TEXT NOT NULL CHECK(length(content_digest)=64),
 body TEXT,
 state TEXT NOT NULL CHECK(state IN ('queued','applied','discarded')),
 invocation TEXT REFERENCES runtime_invocations(invocation),
 disposition TEXT,
 UNIQUE(run_id,input_id),
 CHECK((state='queued' AND body IS NOT NULL AND length(CAST(body AS BLOB)) BETWEEN 1 AND 8192 AND invocation IS NULL AND disposition IS NULL)
    OR (state='applied' AND body IS NULL AND invocation IS NOT NULL AND disposition IS NULL)
    OR (state='discarded' AND body IS NULL AND invocation IS NULL AND disposition IN ('completed','cancelled','limited','failed','recovery_required')))
);
CREATE INDEX pending_agent_inputs ON agent_run_inputs(run_id,seq) WHERE state='queued';
CREATE TRIGGER validate_agent_input BEFORE INSERT ON agent_run_inputs WHEN NEW.state!='queued'
 OR NOT EXISTS(SELECT 1 FROM runs r JOIN agent_thread_runs t USING(run_id) JOIN runtime_runs rr USING(run_id)
  WHERE r.run_id=NEW.run_id AND r.owner=NEW.owner AND t.owner=NEW.owner AND t.thread_id=NEW.thread_id
  AND substr(t.thread_id,1,7)='thread:' AND r.active=1 AND rr.phase IN ('ready','model_pending','tools_pending','awaiting_user'))
 BEGIN SELECT RAISE(ABORT,'invalid run input boundary'); END;
CREATE TRIGGER transition_agent_input BEFORE UPDATE ON agent_run_inputs WHEN
 OLD.seq!=NEW.seq OR OLD.run_id!=NEW.run_id OR OLD.owner!=NEW.owner OR OLD.thread_id!=NEW.thread_id OR OLD.input_id!=NEW.input_id
 OR OLD.content_digest!=NEW.content_digest OR OLD.state!='queued' OR NEW.state='queued'
 OR (NEW.state='applied' AND NOT EXISTS(SELECT 1 FROM runtime_invocations i WHERE i.invocation=NEW.invocation AND i.run_id=NEW.run_id AND i.state='dispatched'))
 BEGIN SELECT RAISE(ABORT,'invalid input transition'); END;
CREATE TRIGGER keep_agent_input BEFORE DELETE ON agent_run_inputs
 BEGIN SELECT RAISE(ABORT,'retained input receipt'); END;
CREATE TRIGGER discard_terminal_agent_inputs AFTER UPDATE OF phase ON runtime_runs
 WHEN NEW.phase IN ('completed','cancelled','limited','failed','recovery_required')
 BEGIN
  UPDATE agent_run_inputs SET state='discarded',body=NULL,disposition=NEW.phase WHERE run_id=NEW.run_id AND state='queued';
 END;
CREATE TRIGGER discard_revoked_agent_inputs AFTER UPDATE OF active ON runs WHEN NEW.active=0
 BEGIN UPDATE agent_run_inputs SET state='discarded',body=NULL,disposition='cancelled' WHERE run_id=NEW.run_id AND state='queued'; END;
CREATE TRIGGER discard_workspace_agent_inputs AFTER UPDATE OF active,version ON local_workspaces WHEN NEW.active=0 OR NEW.version!=OLD.version
 BEGIN UPDATE agent_run_inputs SET state='discarded',body=NULL,disposition='cancelled'
  WHERE state='queued' AND run_id IN(SELECT run_id FROM runtime_workspace_roots WHERE workspace_id=OLD.workspace_id AND owner=OLD.owner);
 END;
PRAGMA user_version=43;
