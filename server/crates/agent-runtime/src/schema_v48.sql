CREATE TABLE agent_invocation_baseline (
 singleton INTEGER PRIMARY KEY CHECK(singleton=1), through_row INTEGER NOT NULL
);
INSERT INTO agent_invocation_baseline SELECT 1,coalesce(max(rowid),0) FROM runtime_invocations;
CREATE TRIGGER keep_attribution_baseline BEFORE UPDATE ON agent_invocation_baseline BEGIN SELECT RAISE(ABORT,'immutable invocation baseline'); END;
CREATE TRIGGER retain_attribution_baseline BEFORE DELETE ON agent_invocation_baseline BEGIN SELECT RAISE(ABORT,'retained invocation baseline'); END;

CREATE TABLE agent_derived_runs (
 run_id TEXT PRIMARY KEY REFERENCES runtime_forks(child_run), parent_invocation TEXT NOT NULL REFERENCES responses(invocation),
 purpose TEXT NOT NULL CHECK(purpose IN ('summary','memory','title')), parent_answer_sha256 TEXT NOT NULL CHECK(length(parent_answer_sha256)=64)
);
CREATE TRIGGER guard_derived_source BEFORE INSERT ON agent_derived_runs WHEN NOT EXISTS (
 SELECT 1 FROM runtime_forks f JOIN runtime_runs parent ON parent.run_id=f.parent_run
 JOIN runtime_runs child ON child.run_id=f.child_run JOIN responses p ON p.invocation=NEW.parent_invocation
 WHERE f.child_run=NEW.run_id AND parent.phase='completed' AND parent.active_invocation=p.invocation
 AND p.run_id=f.parent_run AND child.model_route IS NOT NULL AND child.model_route=parent.model_route
 AND json_extract(child.model_route,'$.policy')='local_only' AND f.reserved_steps=1 AND f.reserved_invocations=1)
 BEGIN SELECT RAISE(ABORT,'invalid derived model source'); END;
CREATE TRIGGER keep_derived_source BEFORE UPDATE ON agent_derived_runs BEGIN SELECT RAISE(ABORT,'immutable derived source'); END;
CREATE TRIGGER retain_derived_source BEFORE DELETE ON agent_derived_runs BEGIN SELECT RAISE(ABORT,'retained derived source'); END;

CREATE TABLE agent_invocation_attributions (
 invocation TEXT PRIMARY KEY REFERENCES runtime_invocations(invocation), run_id TEXT NOT NULL REFERENCES runtime_runs(run_id),
 root_run TEXT NOT NULL REFERENCES runtime_runs(run_id), owner TEXT NOT NULL,
 attempt INTEGER NOT NULL CHECK(attempt>0), segment INTEGER NOT NULL CHECK(segment=0),
 purpose TEXT NOT NULL CHECK(purpose IN('primary','continuation','summary','memory','title')),
 private_local INTEGER NOT NULL CHECK(private_local IN(0,1))
);
CREATE TRIGGER capture_invocation_attribution AFTER INSERT ON runtime_invocations BEGIN
 INSERT INTO agent_invocation_attributions SELECT NEW.invocation,NEW.run_id,coalesce(f.root_run,NEW.run_id),r.owner,NEW.attempt,0,
 coalesce(a.purpose, CASE WHEN NEW.ordinal=1 THEN 'primary' ELSE 'continuation' END),rr.model_route IS NOT NULL
 FROM runs r JOIN runtime_runs rr USING(run_id) LEFT JOIN runtime_fork_positions f ON f.child_run=r.run_id
 LEFT JOIN agent_derived_runs a USING(run_id) WHERE r.run_id=NEW.run_id;
END;
CREATE TRIGGER keep_invocation_attribution BEFORE UPDATE ON agent_invocation_attributions BEGIN SELECT RAISE(ABORT,'immutable invocation attribution'); END;
CREATE TRIGGER retain_invocation_attribution BEFORE DELETE ON agent_invocation_attributions BEGIN SELECT RAISE(ABORT,'retained invocation attribution'); END;
PRAGMA user_version=48;
