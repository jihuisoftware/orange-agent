-- The independent limits cover queued work and unsettled financial obligations.
-- Existing holds are reconstructed without cancelling or releasing any historic job.
LOCK TABLE owners, users, jobs IN SHARE ROW EXCLUSIVE MODE;

CREATE FUNCTION job_admission_open(execution text, settlement text) RETURNS boolean
LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT execution NOT IN ('succeeded','failed','cancelled') OR settlement='pending'
$$;

CREATE TABLE job_admission_owners (
    owner_id text PRIMARY KEY REFERENCES owners(owner_id) ON DELETE CASCADE,
    open_jobs bigint NOT NULL DEFAULT 0 CHECK(open_jobs>=0),
    limit_override integer CHECK(limit_override BETWEEN 0 AND 65535)
);
CREATE TABLE job_admission_users (
    user_id text PRIMARY KEY REFERENCES users(user_id) ON DELETE CASCADE,
    open_jobs bigint NOT NULL DEFAULT 0 CHECK(open_jobs>=0),
    open_limit integer NOT NULL DEFAULT 32 CHECK(open_limit BETWEEN 0 AND 65535)
);

INSERT INTO job_admission_owners(owner_id,open_jobs)
SELECT o.owner_id,count(j.job_id) FROM owners o LEFT JOIN jobs j ON j.owner_id=o.owner_id
    AND job_admission_open(j.execution_state,j.settlement_state) GROUP BY o.owner_id;
INSERT INTO job_admission_users(user_id,open_jobs)
SELECT u.user_id,count(j.job_id) FROM users u LEFT JOIN jobs j ON j.submitting_user_id=u.user_id
    AND job_admission_open(j.execution_state,j.settlement_state) GROUP BY u.user_id;

CREATE FUNCTION initialize_job_admission_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO job_admission_owners(owner_id) VALUES(NEW.owner_id); RETURN NULL; END $$;
CREATE TRIGGER initialize_job_admission_owner AFTER INSERT ON owners
FOR EACH ROW EXECUTE FUNCTION initialize_job_admission_owner();
CREATE FUNCTION initialize_job_admission_user() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO job_admission_users(user_id) VALUES(NEW.user_id); RETURN NULL; END $$;
CREATE TRIGGER initialize_job_admission_user AFTER INSERT ON users
FOR EACH ROW EXECUTE FUNCTION initialize_job_admission_user();

CREATE FUNCTION account_open_job() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE was_open boolean := false; now_open boolean := false;
BEGIN
    IF TG_OP<>'INSERT' THEN was_open:=job_admission_open(OLD.execution_state,OLD.settlement_state); END IF;
    IF TG_OP='DELETE' THEN
        IF was_open THEN RAISE EXCEPTION 'open job cannot be removed' USING ERRCODE='23514'; END IF;
        RETURN NULL;
    END IF;
    IF TG_OP='UPDATE' AND (OLD.owner_id,OLD.submitting_user_id) IS DISTINCT FROM (NEW.owner_id,NEW.submitting_user_id) THEN
        RAISE EXCEPTION 'job admission subject is immutable' USING ERRCODE='23514';
    END IF;
    now_open:=job_admission_open(NEW.execution_state,NEW.settlement_state);
    IF was_open=now_open THEN RETURN NULL; END IF;
    IF now_open THEN
        UPDATE job_admission_owners SET open_jobs=open_jobs+1 WHERE owner_id=NEW.owner_id AND open_jobs<
            coalesce(limit_override,CASE WHEN EXISTS(SELECT 1 FROM organizations WHERE organization_id=NEW.owner_id) THEN 128 ELSE 32 END);
        IF NOT FOUND THEN RAISE EXCEPTION 'job admission limit reached' USING ERRCODE='OA095'; END IF;
        IF NEW.submitting_user_id IS NOT NULL THEN
            UPDATE job_admission_users SET open_jobs=open_jobs+1 WHERE user_id=NEW.submitting_user_id AND open_jobs<open_limit;
            IF NOT FOUND THEN RAISE EXCEPTION 'job admission limit reached' USING ERRCODE='OA095'; END IF;
        END IF;
    ELSE
        UPDATE job_admission_owners SET open_jobs=open_jobs-1 WHERE owner_id=NEW.owner_id AND open_jobs>0;
        IF NOT FOUND THEN RAISE EXCEPTION 'owner admission counter inconsistent' USING ERRCODE='23514'; END IF;
        IF NEW.submitting_user_id IS NOT NULL THEN
            UPDATE job_admission_users SET open_jobs=open_jobs-1 WHERE user_id=NEW.submitting_user_id AND open_jobs>0;
            IF NOT FOUND THEN RAISE EXCEPTION 'user admission counter inconsistent' USING ERRCODE='23514'; END IF;
        END IF;
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER account_open_job AFTER INSERT OR UPDATE OF execution_state,settlement_state,owner_id,submitting_user_id OR DELETE ON jobs
FOR EACH ROW EXECUTE FUNCTION account_open_job();
