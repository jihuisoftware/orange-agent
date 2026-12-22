CREATE TABLE gpu_group_profiles(
 profile_id TEXT PRIMARY KEY, requirements_sha256 TEXT NOT NULL CHECK(length(requirements_sha256)=64)
);
CREATE TABLE gpu_group_reservations(
 group_id TEXT PRIMARY KEY,request_id TEXT NOT NULL UNIQUE, supervisor TEXT NOT NULL REFERENCES supervisors(instance_id), epoch INTEGER NOT NULL,
 profile_id TEXT NOT NULL REFERENCES gpu_group_profiles(profile_id), digest TEXT NOT NULL,
 probe_round TEXT, members INTEGER NOT NULL CHECK(members IN (2,4)), expires_ms INTEGER NOT NULL,
 state TEXT NOT NULL CHECK(state IN ('reserved','draining','quarantined','released')),
 FOREIGN KEY(request_id) REFERENCES broker_commands(request_id) DEFERRABLE INITIALLY DEFERRED
);
CREATE TABLE gpu_group_members(
 group_id TEXT NOT NULL REFERENCES gpu_group_reservations, rank INTEGER NOT NULL CHECK(rank BETWEEN 0 AND 3),
 device_id TEXT NOT NULL REFERENCES slots(device_id),grant_id TEXT NOT NULL UNIQUE REFERENCES grants(grant_id),
 PRIMARY KEY(group_id,rank),UNIQUE(group_id,device_id)
);
CREATE INDEX gpu_group_devices ON gpu_group_members(device_id,group_id);
CREATE TABLE gpu_group_probe_challenges(
 round_id TEXT NOT NULL,group_id TEXT NOT NULL,device_id TEXT NOT NULL,epoch INTEGER NOT NULL,generation INTEGER NOT NULL,
 nonce TEXT NOT NULL UNIQUE,PRIMARY KEY(round_id,group_id,device_id),
 UNIQUE(round_id,group_id,device_id,epoch,generation,nonce),
 FOREIGN KEY(group_id,device_id) REFERENCES gpu_group_members(group_id,device_id)
);
CREATE TRIGGER retain_group_challenge BEFORE UPDATE ON gpu_group_probe_challenges BEGIN SELECT RAISE(ABORT,'immutable group challenge');END;
CREATE TRIGGER retain_group_challenge_delete BEFORE DELETE ON gpu_group_probe_challenges BEGIN SELECT RAISE(ABORT,'retained group challenge');END;
CREATE TABLE gpu_group_probe_receipts(
 round_id TEXT NOT NULL,group_id TEXT NOT NULL REFERENCES gpu_group_reservations,device_id TEXT NOT NULL,
 epoch INTEGER NOT NULL,generation INTEGER NOT NULL,nonce TEXT NOT NULL UNIQUE,evidence_digest TEXT NOT NULL,
 PRIMARY KEY(round_id,group_id,device_id),FOREIGN KEY(round_id,group_id,device_id,epoch,generation,nonce) REFERENCES gpu_group_probe_challenges(round_id,group_id,device_id,epoch,generation,nonce)
);
CREATE VIEW gpu_group_holds AS SELECT m.group_id,m.device_id,m.grant_id
 FROM gpu_group_members m JOIN gpu_group_reservations r USING(group_id) WHERE r.state<>'released';
CREATE TRIGGER no_overlapping_gpu_groups BEFORE INSERT ON gpu_group_members WHEN
 EXISTS(SELECT 1 FROM gpu_group_holds WHERE device_id=NEW.device_id)
 OR NOT EXISTS(SELECT 1 FROM gpu_group_reservations r JOIN grants g ON g.grant_id=NEW.grant_id
    JOIN slots s ON s.device_id=NEW.device_id WHERE r.group_id=NEW.group_id AND r.state='reserved'
    AND NEW.rank<r.members AND g.device_id=NEW.device_id AND g.mode='local' AND g.epoch=r.epoch
    AND g.supervisor=r.supervisor AND g.profile_id=r.profile_id AND g.state='reserved'
    AND s.grant_id=g.grant_id AND s.generation=g.generation AND s.epoch=r.epoch AND s.state='reserved_local')
BEGIN SELECT RAISE(ABORT,'invalid atomic group member'); END;
CREATE TRIGGER retain_group_slot BEFORE UPDATE OF state,grant_id ON slots WHEN
 EXISTS(SELECT 1 FROM gpu_group_holds h WHERE h.device_id=OLD.device_id AND
 (NEW.grant_id IS NOT h.grant_id OR NEW.state NOT IN ('reserved_local','draining','reconciling','quarantined')))
BEGIN SELECT RAISE(ABORT,'group slot requires a collective release'); END;
CREATE TRIGGER retain_group_grant BEFORE UPDATE OF state ON grants WHEN
 EXISTS(SELECT 1 FROM gpu_group_holds h WHERE h.grant_id=OLD.grant_id) AND NEW.state NOT IN('reserved','draining','quarantined')
BEGIN SELECT RAISE(ABORT,'group member cannot start or release alone');END;
CREATE TRIGGER guard_group_transition BEFORE UPDATE ON gpu_group_reservations WHEN
 (NEW.group_id,NEW.request_id,NEW.supervisor,NEW.epoch,NEW.profile_id,NEW.digest,NEW.members,NEW.expires_ms)
 IS NOT (OLD.group_id,OLD.request_id,OLD.supervisor,OLD.epoch,OLD.profile_id,OLD.digest,OLD.members,OLD.expires_ms)
 OR (NEW.probe_round IS NOT OLD.probe_round AND (NEW.state<>'quarantined' OR NEW.probe_round IS NULL OR length(NEW.probe_round)<>36))
 OR NOT (OLD.state=NEW.state OR (OLD.state='reserved' AND NEW.state IN('draining','quarantined'))
   OR (OLD.state='draining' AND NEW.state='quarantined') OR (OLD.state='quarantined' AND NEW.state='released'))
BEGIN SELECT RAISE(ABORT,'invalid group state transition'); END;
CREATE TRIGGER group_release_barrier BEFORE UPDATE OF state ON gpu_group_reservations
WHEN NEW.state='released' AND OLD.state<>'released' AND (NEW.probe_round IS NULL OR NEW.members<>(SELECT count(*)
 FROM gpu_group_probe_receipts p JOIN gpu_group_members m ON m.group_id=p.group_id AND m.device_id=p.device_id
 JOIN slots s ON s.device_id=p.device_id WHERE p.round_id=NEW.probe_round AND p.group_id=NEW.group_id
 AND p.epoch=s.epoch AND p.generation=s.generation AND s.grant_id=m.grant_id AND s.state='quarantined'))
BEGIN SELECT RAISE(ABORT,'every group member needs current cleanup evidence');END;
CREATE TRIGGER guard_group_probe BEFORE INSERT ON gpu_group_probe_receipts WHEN length(NEW.evidence_digest)<>64
 OR NEW.evidence_digest GLOB '*[^0-9a-f]*' OR NOT EXISTS(SELECT 1 FROM gpu_group_reservations r
 JOIN gpu_group_holds m USING(group_id) JOIN slots s USING(device_id) WHERE r.group_id=NEW.group_id
 AND r.state='quarantined' AND r.probe_round=NEW.round_id AND m.device_id=NEW.device_id AND s.grant_id=m.grant_id
 AND s.epoch=NEW.epoch AND s.generation=NEW.generation AND s.state='quarantined')
BEGIN SELECT RAISE(ABORT,'obsolete group cleanup evidence');END;
CREATE TRIGGER retain_group_profile BEFORE UPDATE ON gpu_group_profiles BEGIN SELECT RAISE(ABORT,'immutable group approval');END;
CREATE TRIGGER retain_group_profile_delete BEFORE DELETE ON gpu_group_profiles BEGIN SELECT RAISE(ABORT,'retained group approval');END;
CREATE TRIGGER retain_group BEFORE DELETE ON gpu_group_reservations BEGIN SELECT RAISE(ABORT,'retained group');END;
CREATE TRIGGER retain_group_member BEFORE UPDATE ON gpu_group_members BEGIN SELECT RAISE(ABORT,'immutable group member');END;
CREATE TRIGGER retain_group_member_delete BEFORE DELETE ON gpu_group_members BEGIN SELECT RAISE(ABORT,'retained group member');END;
CREATE TRIGGER retain_group_probe BEFORE UPDATE ON gpu_group_probe_receipts BEGIN SELECT RAISE(ABORT,'immutable group probe');END;
CREATE TRIGGER retain_group_probe_delete BEFORE DELETE ON gpu_group_probe_receipts BEGIN SELECT RAISE(ABORT,'retained group probe');END;
PRAGMA user_version=3;
