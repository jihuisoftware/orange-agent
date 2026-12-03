-- An outstanding offer, granted execution or uncertain outcome occupies one slot
-- until the original attempt is positively rejected or closed.
LOCK TABLE owners,users,organizations,jobs,worker_execution_attempts,worker_dispatch_owners IN SHARE ROW EXCLUSIVE MODE;
CREATE TABLE worker_dispatch_subjects(
    user_id text UNIQUE REFERENCES users(user_id) ON DELETE CASCADE,
    legacy_owner_id text UNIQUE REFERENCES owners(owner_id) ON DELETE CASCADE,
    subject_kind text GENERATED ALWAYS AS(CASE WHEN user_id IS NULL THEN 'legacy_owner' ELSE 'user' END) STORED,
    subject_id text GENERATED ALWAYS AS(coalesce(user_id,legacy_owner_id)) STORED,
    occupied bigint NOT NULL DEFAULT 0 CHECK(occupied>=0),
    slot_limit smallint,
    CHECK(num_nonnulls(user_id,legacy_owner_id)=1),
    CHECK((user_id IS NOT NULL AND slot_limit IS NOT NULL AND slot_limit BETWEEN 0 AND 2)
       OR (legacy_owner_id IS NOT NULL AND slot_limit IS NULL)),
    PRIMARY KEY(subject_kind,subject_id)
);
INSERT INTO worker_dispatch_subjects(user_id,slot_limit,occupied)
SELECT u.user_id,2,count(a.attempt_id) FROM users u LEFT JOIN jobs j ON u.user_id=j.submitting_user_id
LEFT JOIN worker_execution_attempts a ON a.job_id=j.job_id AND a.state IN ('offered','started','unknown') GROUP BY u.user_id;
INSERT INTO worker_dispatch_subjects(legacy_owner_id,occupied)
SELECT o.owner_id,count(a.attempt_id) FROM owners o LEFT JOIN jobs j ON o.owner_id=j.owner_id AND j.submitting_user_id IS NULL
LEFT JOIN worker_execution_attempts a ON a.job_id=j.job_id AND a.state IN ('offered','started','unknown') GROUP BY o.owner_id;

CREATE FUNCTION new_model_dispatch_subject() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_TABLE_NAME='users' THEN INSERT INTO worker_dispatch_subjects(user_id,slot_limit) VALUES(NEW.user_id,2);
    ELSE INSERT INTO worker_dispatch_subjects(legacy_owner_id) VALUES(NEW.owner_id); END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER new_user_model_subject AFTER INSERT ON users FOR EACH ROW EXECUTE FUNCTION new_model_dispatch_subject();
CREATE TRIGGER new_internal_model_subject AFTER INSERT ON owners FOR EACH ROW EXECUTE FUNCTION new_model_dispatch_subject();

CREATE FUNCTION guard_organization_model_limit() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS(SELECT 1 FROM organizations WHERE organization_id=NEW.owner_id) THEN
        RAISE EXCEPTION 'organization model concurrency exhausted' USING ERRCODE='OA096';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER guard_organization_model_limit BEFORE UPDATE OF occupied ON worker_dispatch_owners
FOR EACH ROW WHEN(NEW.occupied>OLD.occupied AND NEW.occupied>10) EXECUTE FUNCTION guard_organization_model_limit();

CREATE FUNCTION count_model_dispatch_subject() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE was_active boolean:=false; is_active boolean:=false; kind text; ident text;
BEGIN
    IF TG_OP<>'INSERT' THEN was_active:=OLD.state IN ('offered','started','unknown'); END IF;
    IF TG_OP<>'DELETE' THEN is_active:=NEW.state IN ('offered','started','unknown'); END IF;
    IF was_active=is_active THEN RETURN NULL; END IF;
    SELECT CASE WHEN submitting_user_id IS NULL THEN 'legacy_owner' ELSE 'user' END,coalesce(submitting_user_id,owner_id)
      INTO STRICT kind,ident FROM jobs WHERE job_id=coalesce(NEW.job_id,OLD.job_id);
    IF is_active THEN
        UPDATE worker_dispatch_subjects SET occupied=occupied+1 WHERE subject_kind=kind AND subject_id=ident
          AND (slot_limit IS NULL OR occupied<slot_limit);
        IF NOT FOUND THEN RAISE EXCEPTION 'model subject concurrency exhausted' USING ERRCODE='OA096'; END IF;
    ELSE
        UPDATE worker_dispatch_subjects SET occupied=occupied-1 WHERE subject_kind=kind AND subject_id=ident AND occupied>0;
        IF NOT FOUND THEN RAISE EXCEPTION 'model subject counter inconsistent' USING ERRCODE='23514'; END IF;
    END IF;
    RETURN NULL;
END $$;
-- The owner accounting trigger sorts first. Both counters change in the same offer/closure transaction.
CREATE TRIGGER count_model_dispatch_subject AFTER INSERT OR UPDATE OF state OR DELETE ON worker_execution_attempts
FOR EACH ROW EXECUTE FUNCTION count_model_dispatch_subject();
