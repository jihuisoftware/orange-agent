CREATE TABLE runtime_forks(
 child_run TEXT PRIMARY KEY REFERENCES runtime_runs(run_id),
 parent_run TEXT NOT NULL REFERENCES runtime_runs(run_id),
 source_id TEXT NOT NULL, source_hash TEXT NOT NULL CHECK(length(source_hash)=64),
 reviewed_head_id TEXT NOT NULL, reviewed_head_hash TEXT NOT NULL CHECK(length(reviewed_head_hash)=64),
 reserved_steps INTEGER NOT NULL CHECK(reserved_steps BETWEEN 1 AND 50),
 reserved_invocations INTEGER NOT NULL CHECK(reserved_invocations BETWEEN 1 AND 100),
 FOREIGN KEY(parent_run,source_id) REFERENCES runtime_checkpoints(run_id,checkpoint_id),
 FOREIGN KEY(parent_run,reviewed_head_id) REFERENCES runtime_checkpoints(run_id,checkpoint_id),
 CHECK(parent_run<>child_run)
);
CREATE INDEX runtime_forks_parent ON runtime_forks(parent_run);
CREATE INDEX runtime_fork_events ON events(kind,run_id) WHERE kind IN('run.forked','run.fork_budget_allocated');
CREATE TRIGGER validate_fork BEFORE INSERT ON runtime_forks WHEN NOT EXISTS(
 SELECT 1 FROM runtime_checkpoints src JOIN runtime_checkpoint_heads h USING(run_id)
 JOIN runtime_runs parent ON parent.run_id=src.run_id JOIN runtime_runs child ON child.run_id=NEW.child_run
 JOIN runs pr ON pr.run_id=parent.run_id JOIN runs cr ON cr.run_id=child.run_id
 WHERE src.run_id=NEW.parent_run AND src.checkpoint_id=NEW.source_id AND src.record_hash=NEW.source_hash
 AND h.checkpoint_id=NEW.reviewed_head_id AND h.record_hash=NEW.reviewed_head_hash AND src.depth<=h.depth
 AND pr.active=1 AND cr.active=1 AND pr.owner=cr.owner AND pr.policy=cr.policy AND parent.environment=child.environment
 AND child.phase='ready' AND child.steps=0 AND child.invocations=0 AND parent.phase IN('ready','completed')
 AND NEW.reserved_steps=json_extract(child.config,'$.max_steps') AND NEW.reserved_invocations=json_extract(child.config,'$.max_invocations')
 AND NEW.reserved_steps+parent.steps+(SELECT coalesce(sum(reserved_steps),0) FROM runtime_forks WHERE parent_run=parent.run_id)<=json_extract(parent.config,'$.max_steps')
 AND NEW.reserved_invocations+parent.invocations+(SELECT coalesce(sum(reserved_invocations),0) FROM runtime_forks WHERE parent_run=parent.run_id)<=json_extract(parent.config,'$.max_invocations')
)
BEGIN SELECT RAISE(ABORT,'fork source or allocation changed'); END;
CREATE TRIGGER immutable_fork BEFORE UPDATE ON runtime_forks
BEGIN SELECT RAISE(ABORT,'immutable run fork'); END;
CREATE TRIGGER retain_fork BEFORE DELETE ON runtime_forks
BEGIN SELECT RAISE(ABORT,'retained fork allocation'); END;
PRAGMA user_version=38;
