CREATE TABLE agent_tool_view_baseline(singleton INTEGER PRIMARY KEY CHECK(singleton=1),through_row INTEGER NOT NULL CHECK(through_row>=0));
INSERT INTO agent_tool_view_baseline VALUES(1,(SELECT coalesce(max(rowid),0) FROM runtime_invocations));
CREATE TABLE agent_tool_view_changes(
 run_id TEXT NOT NULL REFERENCES runtime_runs(run_id),revision INTEGER NOT NULL CHECK(revision BETWEEN 1 AND 256),
 change_id TEXT NOT NULL,request_digest TEXT NOT NULL CHECK(length(request_digest)=64),tools TEXT NOT NULL CHECK(json_valid(tools) AND json_type(tools)='array' AND json_array_length(tools)<=4),
 PRIMARY KEY(run_id,revision),UNIQUE(run_id,change_id)
);
CREATE TABLE agent_tool_view_snapshots(
 invocation TEXT PRIMARY KEY REFERENCES runtime_invocations(invocation),run_id TEXT NOT NULL REFERENCES runtime_runs(run_id),revision INTEGER NOT NULL CHECK(revision BETWEEN 0 AND 256)
);
CREATE TRIGGER validate_tool_view_change BEFORE INSERT ON agent_tool_view_changes WHEN
 NEW.revision!=(SELECT coalesce(max(revision),0)+1 FROM agent_tool_view_changes WHERE run_id=NEW.run_id)
 OR NOT EXISTS(SELECT 1 FROM runs r JOIN runtime_runs rr USING(run_id) JOIN agent_thread_runs t USING(run_id) WHERE r.run_id=NEW.run_id AND r.active=1 AND r.owner=t.owner
 AND substr(t.thread_id,1,7)='thread:' AND rr.phase IN('ready','model_pending','tools_pending','awaiting_user'))
 BEGIN SELECT RAISE(ABORT,'invalid next-step tool selection'); END;
CREATE TRIGGER validate_tool_view_snapshot BEFORE INSERT ON agent_tool_view_snapshots WHEN
 NOT EXISTS(SELECT 1 FROM runtime_invocations i JOIN agent_thread_runs t USING(run_id) WHERE i.invocation=NEW.invocation AND i.run_id=NEW.run_id AND substr(t.thread_id,1,7)='thread:' AND i.state='dispatched')
 OR NEW.revision!=(SELECT coalesce(max(revision),0) FROM agent_tool_view_changes WHERE run_id=NEW.run_id)
 BEGIN SELECT RAISE(ABORT,'invalid dispatch selection'); END;
CREATE TRIGGER keep_tool_view_change BEFORE UPDATE ON agent_tool_view_changes BEGIN SELECT RAISE(ABORT,'immutable tool selection'); END;
CREATE TRIGGER retain_tool_view_change BEFORE DELETE ON agent_tool_view_changes BEGIN SELECT RAISE(ABORT,'retained tool selection'); END;
CREATE TRIGGER keep_tool_view_snapshot BEFORE UPDATE ON agent_tool_view_snapshots BEGIN SELECT RAISE(ABORT,'immutable invocation selection'); END;
CREATE TRIGGER retain_tool_view_snapshot BEFORE DELETE ON agent_tool_view_snapshots BEGIN SELECT RAISE(ABORT,'retained invocation selection'); END;
CREATE TRIGGER keep_tool_view_baseline BEFORE UPDATE ON agent_tool_view_baseline BEGIN SELECT RAISE(ABORT,'immutable selection watermark'); END;
CREATE TRIGGER retain_tool_view_baseline BEFORE DELETE ON agent_tool_view_baseline BEGIN SELECT RAISE(ABORT,'retained selection watermark'); END;
PRAGMA user_version=44;
