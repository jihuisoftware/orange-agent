CREATE TABLE agent_threads(
 owner TEXT NOT NULL,thread_id TEXT NOT NULL,origin TEXT NOT NULL CHECK(origin IN('explicit','legacy')),
 PRIMARY KEY(owner,thread_id),
 CHECK((origin='explicit' AND substr(thread_id,1,7)='thread:') OR (origin='legacy' AND substr(thread_id,1,7)='legacy:')),
 CHECK(length(thread_id) BETWEEN 8 AND 135 AND substr(thread_id,8) NOT GLOB '*[^a-zA-Z0-9_.:-]*')
);
CREATE TABLE agent_thread_runs(
 run_id TEXT PRIMARY KEY REFERENCES runs(run_id) DEFERRABLE INITIALLY DEFERRED,
 owner TEXT NOT NULL,thread_id TEXT NOT NULL,FOREIGN KEY(owner,thread_id) REFERENCES agent_threads(owner,thread_id)
);
CREATE INDEX agent_thread_members ON agent_thread_runs(owner,thread_id,run_id);
INSERT INTO agent_threads(owner,thread_id,origin) SELECT owner,'legacy:'||run_id,'legacy' FROM runs;
INSERT INTO agent_thread_runs(run_id,owner,thread_id) SELECT run_id,owner,'legacy:'||run_id FROM runs;
CREATE TRIGGER guard_thread_binding BEFORE INSERT ON agent_thread_runs WHEN
 EXISTS(SELECT 1 FROM runs r WHERE r.run_id=NEW.run_id AND r.owner<>NEW.owner)
 OR (substr(NEW.thread_id,1,7)='legacy:' AND NEW.thread_id<>'legacy:'||NEW.run_id)
BEGIN SELECT RAISE(ABORT,'cross-owner or mismatched thread binding');END;
CREATE TRIGGER bind_legacy_run AFTER INSERT ON runs BEGIN
 SELECT CASE WHEN EXISTS(SELECT 1 FROM agent_thread_runs t WHERE t.run_id=NEW.run_id AND t.owner<>NEW.owner)
 THEN RAISE(ABORT,'initial run owner differs from thread') END;
 INSERT INTO agent_threads(owner,thread_id,origin)
 SELECT NEW.owner,'legacy:'||NEW.run_id,'legacy' WHERE NOT EXISTS(SELECT 1 FROM agent_thread_runs WHERE run_id=NEW.run_id);
 INSERT INTO agent_thread_runs(run_id,owner,thread_id)
 SELECT NEW.run_id,NEW.owner,'legacy:'||NEW.run_id WHERE NOT EXISTS(SELECT 1 FROM agent_thread_runs WHERE run_id=NEW.run_id);
END;
CREATE TRIGGER keep_agent_thread BEFORE UPDATE ON agent_threads BEGIN SELECT RAISE(ABORT,'immutable thread');END;
CREATE TRIGGER retain_agent_thread BEFORE DELETE ON agent_threads BEGIN SELECT RAISE(ABORT,'retained thread');END;
CREATE TRIGGER keep_thread_run BEFORE UPDATE ON agent_thread_runs BEGIN SELECT RAISE(ABORT,'immutable thread membership');END;
CREATE TRIGGER retain_thread_run BEFORE DELETE ON agent_thread_runs BEGIN SELECT RAISE(ABORT,'retained thread membership');END;
CREATE TRIGGER retain_thread_owner BEFORE UPDATE OF owner,run_id ON runs WHEN (NEW.owner,NEW.run_id) IS NOT (OLD.owner,OLD.run_id)
BEGIN SELECT RAISE(ABORT,'immutable bound run owner');END;
CREATE TABLE agent_host_event_baseline(singleton INTEGER PRIMARY KEY CHECK(singleton=1),through_seq INTEGER NOT NULL CHECK(through_seq>=0));
INSERT INTO agent_host_event_baseline SELECT 1,coalesce(max(seq),0) FROM events;
CREATE INDEX agent_host_model_anchors ON events(seq) WHERE kind IN('model.dispatched','model.committed');
CREATE TABLE agent_model_event_links(seq INTEGER PRIMARY KEY REFERENCES events(seq),run_id TEXT NOT NULL REFERENCES runtime_runs(run_id),
 invocation TEXT NOT NULL REFERENCES runtime_invocations(invocation));
CREATE TRIGGER guard_agent_model_event_link BEFORE INSERT ON agent_model_event_links WHEN NOT EXISTS(
 SELECT 1 FROM events e JOIN runtime_invocations i ON i.run_id=e.run_id WHERE e.seq=NEW.seq AND e.run_id=NEW.run_id AND i.invocation=NEW.invocation
 AND e.operation_id IS NULL AND e.kind IN('model.dispatched','model.committed'))
 BEGIN SELECT RAISE(ABORT,'model event identity mismatch');END;
CREATE TRIGGER keep_agent_model_link BEFORE UPDATE ON agent_model_event_links BEGIN SELECT RAISE(ABORT,'immutable model event');END;
CREATE TRIGGER retain_agent_model_link BEFORE DELETE ON agent_model_event_links BEGIN SELECT RAISE(ABORT,'retained model event');END;
CREATE TRIGGER keep_agent_event_baseline BEFORE UPDATE ON agent_host_event_baseline BEGIN SELECT RAISE(ABORT,'immutable migration watermark');END;
CREATE TRIGGER retain_agent_event_baseline BEFORE DELETE ON agent_host_event_baseline BEGIN SELECT RAISE(ABORT,'retained migration watermark');END;
PRAGMA user_version=42;
