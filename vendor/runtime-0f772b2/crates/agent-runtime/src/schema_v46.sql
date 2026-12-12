ALTER TABLE runtime_runs ADD COLUMN quoted_paths TEXT CHECK(quoted_paths IS NULL OR
 (json_valid(quoted_paths) AND json_type(quoted_paths)='array' AND json_array_length(quoted_paths) BETWEEN 1 AND 4));
CREATE TRIGGER keep_quoted_paths BEFORE UPDATE OF quoted_paths ON runtime_runs
 WHEN OLD.quoted_paths IS NOT NEW.quoted_paths BEGIN SELECT RAISE(ABORT,'immutable quoted paths'); END;

CREATE TABLE agent_quote_answers (
 run_id TEXT PRIMARY KEY REFERENCES runtime_runs(run_id),
 invocation TEXT NOT NULL UNIQUE REFERENCES runtime_invocations(invocation),
 answer_sha256 TEXT NOT NULL CHECK(length(answer_sha256)=64),
 sources_sha256 TEXT NOT NULL CHECK(length(sources_sha256)=64),
 source_count INTEGER NOT NULL CHECK(source_count BETWEEN 1 AND 4)
);
CREATE TRIGGER validate_quote_answer BEFORE INSERT ON agent_quote_answers WHEN NOT EXISTS(
 SELECT 1 FROM runtime_runs rr JOIN runtime_invocations i USING(run_id) JOIN responses p USING(invocation)
 WHERE rr.run_id=NEW.run_id AND rr.quoted_paths IS NOT NULL AND rr.phase='completed'
 AND i.invocation=NEW.invocation AND i.state='committed' AND rr.active_invocation=i.invocation
 AND json_array_length(rr.quoted_paths)=NEW.source_count AND rr.final_text=json_extract(p.body,'$.text'))
 BEGIN SELECT RAISE(ABORT,'unverified answer binding'); END;
CREATE TRIGGER keep_quote_answer BEFORE UPDATE ON agent_quote_answers BEGIN SELECT RAISE(ABORT,'immutable quote answer'); END;
CREATE TRIGGER retain_quote_answer BEFORE DELETE ON agent_quote_answers BEGIN SELECT RAISE(ABORT,'retained quote answer'); END;
PRAGMA user_version=46;
