-- Keep the original timestamps, bounds and typed gateway observations. A 429 can be reported independently of a model context limit.
ALTER TABLE runtime_model_observations RENAME TO runtime_model_observations_v48;
CREATE TABLE runtime_model_observations (
 invocation TEXT PRIMARY KEY REFERENCES runtime_invocations(invocation) ON DELETE CASCADE,
 kind TEXT NOT NULL CHECK(kind IN ('call_time_limit','gateway_failed','run_deadline','host_reopened')),
 observed_at INTEGER NOT NULL,wait_limit_ms INTEGER,elapsed_ms INTEGER,adapter_code TEXT,
 CHECK((kind='host_reopened' AND wait_limit_ms IS NULL AND elapsed_ms IS NULL)
    OR (kind!='host_reopened' AND wait_limit_ms IS NOT NULL AND wait_limit_ms BETWEEN 0 AND 120000 AND elapsed_ms IS NOT NULL AND elapsed_ms>=0)),
 CHECK(adapter_code IS NULL OR (kind='gateway_failed' AND adapter_code IN ('unclassified','identity_changed','invalid','unavailable','protocol','limit','incomplete','cancelled','rate_limited')))
);
INSERT INTO runtime_model_observations(invocation,kind,observed_at,wait_limit_ms,elapsed_ms,adapter_code)
 SELECT invocation,kind,observed_at,wait_limit_ms,elapsed_ms,adapter_code FROM runtime_model_observations_v48;
DROP TABLE runtime_model_observations_v48;
CREATE TRIGGER immutable_model_observation BEFORE UPDATE ON runtime_model_observations
 BEGIN SELECT RAISE(ABORT,'immutable model observation'); END;
PRAGMA user_version=49;
