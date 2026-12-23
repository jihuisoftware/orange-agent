CREATE TABLE runtime_checkpoint_format(
 singleton INTEGER PRIMARY KEY CHECK(singleton=1),format INTEGER NOT NULL CHECK(format=1),projection INTEGER NOT NULL CHECK(projection=1)
);
INSERT INTO runtime_checkpoint_format VALUES(1,1,1);
CREATE TABLE runtime_checkpoints(
 run_id TEXT NOT NULL REFERENCES runtime_runs(run_id) ON DELETE CASCADE,
 checkpoint_id TEXT PRIMARY KEY,parent_id TEXT,parent_hash TEXT,
 depth INTEGER NOT NULL CHECK(depth>0),record_hash TEXT NOT NULL CHECK(length(record_hash)=64),
 snapshot TEXT NOT NULL CHECK(json_valid(snapshot)),UNIQUE(run_id,checkpoint_id),UNIQUE(run_id,depth),
 FOREIGN KEY(run_id,parent_id) REFERENCES runtime_checkpoints(run_id,checkpoint_id),
 CHECK((depth=1 AND parent_id IS NULL AND parent_hash IS NULL)
     OR(depth>1 AND parent_id IS NOT NULL AND length(parent_hash)=64))
);
CREATE TRIGGER checkpoint_predecessor BEFORE INSERT ON runtime_checkpoints
WHEN NEW.depth<>(SELECT coalesce(max(depth),0)+1 FROM runtime_checkpoints WHERE run_id=NEW.run_id)
 OR (NEW.depth>1 AND NOT EXISTS(SELECT 1 FROM runtime_checkpoints WHERE run_id=NEW.run_id AND depth=NEW.depth-1
     AND checkpoint_id=NEW.parent_id AND record_hash=NEW.parent_hash))
BEGIN SELECT RAISE(ABORT,'checkpoint predecessor changed'); END;
CREATE TRIGGER immutable_runtime_checkpoint BEFORE UPDATE ON runtime_checkpoints
BEGIN SELECT RAISE(ABORT,'immutable checkpoint'); END;
CREATE TRIGGER retain_runtime_checkpoint BEFORE DELETE ON runtime_checkpoints
WHEN EXISTS(SELECT 1 FROM runtime_runs WHERE run_id=OLD.run_id)
BEGIN SELECT RAISE(ABORT,'retained run checkpoint'); END;
CREATE TABLE runtime_checkpoint_heads(
 run_id TEXT PRIMARY KEY REFERENCES runtime_runs(run_id) ON DELETE CASCADE,
 checkpoint_id TEXT NOT NULL,record_hash TEXT NOT NULL,depth INTEGER NOT NULL CHECK(depth>0),
 FOREIGN KEY(run_id,checkpoint_id) REFERENCES runtime_checkpoints(run_id,checkpoint_id)
);
CREATE TRIGGER advance_checkpoint_head AFTER INSERT ON runtime_checkpoints
BEGIN
 INSERT INTO runtime_checkpoint_heads(run_id,checkpoint_id,record_hash,depth)
 VALUES(NEW.run_id,NEW.checkpoint_id,NEW.record_hash,NEW.depth)
 ON CONFLICT(run_id) DO UPDATE SET checkpoint_id=excluded.checkpoint_id,record_hash=excluded.record_hash,depth=excluded.depth
 WHERE runtime_checkpoint_heads.checkpoint_id=NEW.parent_id AND runtime_checkpoint_heads.record_hash=NEW.parent_hash
 AND runtime_checkpoint_heads.depth+1=NEW.depth;
 SELECT CASE WHEN changes()<>1 THEN RAISE(ABORT,'checkpoint head changed') END;
END;
PRAGMA user_version=37;
