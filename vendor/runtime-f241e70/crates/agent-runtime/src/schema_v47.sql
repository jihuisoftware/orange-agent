ALTER TABLE runtime_runs ADD COLUMN model_route TEXT CHECK(model_route IS NULL OR
 (json_valid(model_route) AND json_type(model_route)='object'));
CREATE TRIGGER keep_run_model_route BEFORE UPDATE OF model_route ON runtime_runs
 WHEN OLD.model_route IS NOT NEW.model_route BEGIN SELECT RAISE(ABORT,'immutable model route'); END;
PRAGMA user_version=47;
