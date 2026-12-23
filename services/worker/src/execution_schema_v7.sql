-- An observed CUDA residency is not a release. Keep one unfinished grant
-- until the broker has checked the hardware and its receipt is durable.
CREATE TABLE gpu_residency (
 singleton INTEGER PRIMARY KEY CHECK(singleton=1),
 command_id TEXT UNIQUE NOT NULL REFERENCES cpu_runs(command_id),
 instance_id TEXT UNIQUE NOT NULL,
 grant_id TEXT UNIQUE NOT NULL,
 engine_scope TEXT NOT NULL CHECK(length(engine_scope)=64),
 pid INTEGER NOT NULL CHECK(pid>0),
 total_mib INTEGER NOT NULL CHECK(total_mib BETWEEN 1 AND 1048576),
 before_mib INTEGER NOT NULL CHECK(before_mib BETWEEN 1 AND total_mib),
 lowest_free_mib INTEGER NOT NULL CHECK(lowest_free_mib BETWEEN 0 AND before_mib)
);
CREATE TRIGGER gpu_residency_immutable BEFORE UPDATE ON gpu_residency WHEN
 OLD.command_id!=NEW.command_id OR OLD.instance_id!=NEW.instance_id OR OLD.grant_id!=NEW.grant_id
 OR OLD.engine_scope!=NEW.engine_scope OR OLD.pid!=NEW.pid OR OLD.total_mib!=NEW.total_mib
 OR OLD.before_mib!=NEW.before_mib OR NEW.lowest_free_mib>OLD.lowest_free_mib
BEGIN SELECT RAISE(ABORT,'GPU reservation mismatch'); END;
CREATE TRIGGER gpu_residency_release BEFORE DELETE ON gpu_residency WHEN NOT EXISTS(
 SELECT 1 FROM cpu_cleanup_facts c JOIN cpu_runs r USING(command_id)
 WHERE c.command_id=OLD.command_id AND c.model_instance_id=OLD.instance_id AND r.cleanup_confirmed=1)
BEGIN SELECT RAISE(ABORT,'GPU cleanup not recorded'); END;
PRAGMA user_version=7;
