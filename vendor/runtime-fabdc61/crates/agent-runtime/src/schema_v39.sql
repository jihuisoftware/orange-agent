CREATE TABLE runtime_fork_positions(
 child_run TEXT PRIMARY KEY REFERENCES runtime_forks(child_run),
 root_run TEXT NOT NULL REFERENCES runtime_runs(run_id),
 depth INTEGER NOT NULL CHECK(depth>0)
);
CREATE INDEX runtime_fork_family ON runtime_fork_positions(root_run,depth);
CREATE TABLE runtime_fork_quarantines(
 root_run TEXT PRIMARY KEY REFERENCES runtime_runs(run_id),
 reason TEXT NOT NULL CHECK(reason='legacy_family_limit')
);
CREATE TABLE runtime_fork_fences(
 child_run TEXT PRIMARY KEY REFERENCES runtime_forks(child_run),
 reason TEXT NOT NULL CHECK(reason IN('parent_revoked','legacy_family_limit'))
);
WITH RECURSIVE lineage(child,root,depth) AS (
 SELECT f.child_run,f.parent_run,1 FROM runtime_forks f
 WHERE NOT EXISTS(SELECT 1 FROM runtime_forks p WHERE p.child_run=f.parent_run)
 UNION ALL SELECT f.child_run,l.root,l.depth+1 FROM lineage l JOIN runtime_forks f ON f.parent_run=l.child
)
INSERT INTO runtime_fork_positions SELECT * FROM lineage;
-- A cycle is unreachable from any root. Reject that migration entirely.
CREATE TABLE runtime_fork_migration_check(ok INTEGER CHECK(ok=1));
INSERT INTO runtime_fork_migration_check
 SELECT (SELECT count(*) FROM runtime_fork_positions)=(SELECT count(*) FROM runtime_forks);
DROP TABLE runtime_fork_migration_check;

CREATE VIEW runtime_fork_occupied AS
 SELECT p.root_run,p.child_run FROM runtime_fork_positions p JOIN runtime_runs rr ON rr.run_id=p.child_run
 JOIN runs r ON r.run_id=p.child_run
 WHERE (r.active=1 AND rr.phase IN('ready','tools_pending','awaiting_user','model_pending','recovery_required'))
 OR EXISTS(SELECT 1 FROM runtime_invocations i WHERE i.run_id=p.child_run AND i.state IN('dispatched','unknown'))
 OR EXISTS(SELECT 1 FROM operations o WHERE o.run_id=p.child_run AND o.state IN('dispatching','unknown'));
CREATE VIEW runtime_fork_capacity AS
 SELECT r.run_id,coalesce(p.root_run,r.run_id) AS root_run,coalesce(p.depth,0) AS depth,
 (SELECT count(*) FROM runtime_fork_positions m WHERE m.root_run=coalesce(p.root_run,r.run_id)) AS children,
 (SELECT count(*) FROM runtime_fork_occupied a WHERE a.root_run=coalesce(p.root_run,r.run_id)) AS occupied,
 EXISTS(SELECT 1 FROM runtime_fork_quarantines q WHERE q.root_run=coalesce(p.root_run,r.run_id)) AS quarantined,
 max(0,json_extract(r.config,'$.max_steps')-r.steps-(SELECT coalesce(sum(f.reserved_steps),0) FROM runtime_forks f WHERE f.parent_run=r.run_id)) AS remaining_steps,
 max(0,json_extract(r.config,'$.max_invocations')-r.invocations-(SELECT coalesce(sum(f.reserved_invocations),0) FROM runtime_forks f WHERE f.parent_run=r.run_id)) AS remaining_invocations
 FROM runtime_runs r LEFT JOIN runtime_fork_positions p ON p.child_run=r.run_id;

INSERT INTO runtime_fork_quarantines
 SELECT root_run,'legacy_family_limit' FROM runtime_fork_positions p GROUP BY root_run
 HAVING max(depth)>2 OR count(*)>8 OR (SELECT count(*) FROM runtime_fork_occupied o WHERE o.root_run=p.root_run)>4;

CREATE TRIGGER guard_fork_capacity BEFORE INSERT ON runtime_forks
WHEN NOT EXISTS(SELECT 1 FROM runtime_fork_capacity WHERE run_id=NEW.parent_run AND NOT quarantined AND depth<2 AND children<8 AND occupied<4)
BEGIN SELECT RAISE(ABORT,'fork family capacity or authority changed'); END;
CREATE TRIGGER index_fork_position AFTER INSERT ON runtime_forks
BEGIN
 INSERT INTO runtime_fork_positions(child_run,root_run,depth)
 SELECT NEW.child_run,root_run,depth+1 FROM runtime_fork_capacity WHERE run_id=NEW.parent_run;
 SELECT CASE WHEN changes()<>1 THEN RAISE(ABORT,'missing fork position') END;
END;
CREATE TRIGGER immutable_fork_position BEFORE UPDATE ON runtime_fork_positions BEGIN SELECT RAISE(ABORT,'immutable fork position'); END;
CREATE TRIGGER retain_fork_position BEFORE DELETE ON runtime_fork_positions BEGIN SELECT RAISE(ABORT,'retained fork position'); END;
CREATE TRIGGER immutable_fork_fence BEFORE UPDATE ON runtime_fork_fences BEGIN SELECT RAISE(ABORT,'immutable fork fence'); END;
CREATE TRIGGER retain_fork_fence BEFORE DELETE ON runtime_fork_fences BEGIN SELECT RAISE(ABORT,'retained fork fence'); END;
CREATE TRIGGER immutable_fork_quarantine BEFORE UPDATE ON runtime_fork_quarantines BEGIN SELECT RAISE(ABORT,'immutable fork quarantine'); END;
CREATE TRIGGER retain_fork_quarantine BEFORE DELETE ON runtime_fork_quarantines BEGIN SELECT RAISE(ABORT,'retained fork quarantine'); END;
CREATE TRIGGER apply_fork_fence AFTER INSERT ON runtime_fork_fences
BEGIN
 UPDATE runs SET active=0 WHERE run_id=NEW.child_run AND active=1;
 UPDATE runtime_invocations SET state='unknown' WHERE run_id=NEW.child_run AND state='dispatched';
 UPDATE operations SET state='unknown' WHERE run_id=NEW.child_run AND state='dispatching';
 UPDATE runtime_questions SET state='cancelled' WHERE run_id=NEW.child_run AND state='pending';
 UPDATE runtime_runs SET phase='cancelled',failure=NEW.reason WHERE run_id=NEW.child_run AND phase NOT IN('completed','cancelled','failed','limited');
 INSERT INTO events(run_id,kind) VALUES(NEW.child_run,'run.fork_fenced');
END;
CREATE TRIGGER propagate_fork_revocation AFTER UPDATE OF active ON runs
WHEN OLD.active=1 AND NEW.active=0 AND EXISTS(SELECT 1 FROM runtime_forks WHERE parent_run=NEW.run_id)
BEGIN
 INSERT OR IGNORE INTO runtime_fork_fences(child_run,reason)
 SELECT descendant,'parent_revoked' FROM (
   WITH RECURSIVE descendants(descendant) AS (
     SELECT child_run FROM runtime_forks WHERE parent_run=NEW.run_id
     UNION SELECT f.child_run FROM descendants d JOIN runtime_forks f ON f.parent_run=d.descendant
   ) SELECT descendant FROM descendants
 );
END;
-- Upgrade v38 histories without restoring revoked authority or releasing unresolved effects.
INSERT OR IGNORE INTO runtime_fork_fences
 SELECT p.child_run,'legacy_family_limit' FROM runtime_fork_positions p JOIN runtime_fork_quarantines q USING(root_run);
WITH RECURSIVE revoked(child) AS (
 SELECT f.child_run FROM runtime_forks f JOIN runs p ON p.run_id=f.parent_run WHERE p.active=0
 UNION SELECT f.child_run FROM revoked r JOIN runtime_forks f ON f.parent_run=r.child
)
INSERT OR IGNORE INTO runtime_fork_fences SELECT child,'parent_revoked' FROM revoked;
PRAGMA user_version=39;
