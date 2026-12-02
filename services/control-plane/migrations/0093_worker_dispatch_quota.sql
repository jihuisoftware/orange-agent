-- Fence admission while reconstructing the current quota from authoritative attempts.
LOCK TABLE owners, worker_execution_attempts IN SHARE ROW EXCLUSIVE MODE;

CREATE TABLE worker_dispatch_owners (
    owner_id text PRIMARY KEY REFERENCES owners(owner_id) ON DELETE CASCADE,
    concurrency_limit integer NOT NULL DEFAULT 2 CHECK (concurrency_limit BETWEEN 0 AND 1024),
    occupied bigint NOT NULL DEFAULT 0 CHECK (occupied >= 0),
    last_offer bigint NOT NULL DEFAULT 0 CHECK (last_offer >= 0)
);

INSERT INTO worker_dispatch_owners (owner_id, occupied, last_offer)
SELECT o.owner_id, count(a.attempt_id) FILTER (WHERE a.state IN ('offered','started','unknown')),
       coalesce(max(a.fencing_token), 0)
FROM owners o LEFT JOIN jobs j USING(owner_id) LEFT JOIN worker_execution_attempts a USING(job_id)
GROUP BY o.owner_id;

CREATE FUNCTION initialize_worker_dispatch_owner() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO worker_dispatch_owners(owner_id) VALUES (NEW.owner_id);
    RETURN NEW;
END $$;
CREATE TRIGGER initialize_worker_dispatch_owner AFTER INSERT ON owners
FOR EACH ROW EXECUTE FUNCTION initialize_worker_dispatch_owner();

CREATE FUNCTION account_worker_dispatch_slot() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    was_occupied boolean := false;
    is_occupied boolean := false;
    subject text;
BEGIN
    IF TG_OP <> 'INSERT' THEN
        was_occupied := OLD.state IN ('offered','started','unknown');
    END IF;
    IF TG_OP = 'DELETE' AND was_occupied THEN
        RAISE EXCEPTION 'unresolved worker attempt cannot be removed' USING ERRCODE='23514';
    END IF;
    IF TG_OP <> 'DELETE' THEN
        is_occupied := NEW.state IN ('offered','started','unknown');
    END IF;
    IF was_occupied = is_occupied THEN RETURN NULL; END IF;
    IF is_occupied THEN
        SELECT owner_id INTO STRICT subject FROM jobs WHERE job_id=NEW.job_id;
        UPDATE worker_dispatch_owners SET occupied=occupied+1, last_offer=greatest(last_offer,NEW.fencing_token)
        WHERE owner_id=subject AND occupied < concurrency_limit;
        IF NOT FOUND THEN RAISE EXCEPTION 'owner dispatch quota exhausted' USING ERRCODE='OA093'; END IF;
    ELSE
        SELECT owner_id INTO STRICT subject FROM jobs WHERE job_id=OLD.job_id;
        UPDATE worker_dispatch_owners SET occupied=occupied-1 WHERE owner_id=subject AND occupied>0;
        IF NOT FOUND THEN RAISE EXCEPTION 'owner dispatch slot missing' USING ERRCODE='23514'; END IF;
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER account_worker_dispatch_slot AFTER INSERT OR UPDATE OF state OR DELETE ON worker_execution_attempts
FOR EACH ROW EXECUTE FUNCTION account_worker_dispatch_slot();
