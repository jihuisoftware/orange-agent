CREATE TABLE budget_root_closures (
    root_budget_id text PRIMARY KEY,
    owner_id text NOT NULL,
    closure_id text NOT NULL UNIQUE,
    requested_by text NOT NULL REFERENCES users(user_id),
    request_key text NOT NULL,
    request_digest text NOT NULL CHECK(request_digest ~ '^[a-f0-9]{64}$'),
    reason text NOT NULL CHECK(reason='cancelled'),
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    FOREIGN KEY(root_budget_id,owner_id) REFERENCES budget_roots(root_budget_id,owner_id),
    UNIQUE(owner_id,request_key)
);
CREATE TRIGGER immutable_budget_closure BEFORE UPDATE OR DELETE ON budget_root_closures
FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

CREATE TABLE budget_closure_job_stops (
    job_id text PRIMARY KEY REFERENCES jobs(job_id),
    root_budget_id text NOT NULL REFERENCES budget_root_closures(root_budget_id),
    retry_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX due_budget_job_stops ON budget_closure_job_stops(retry_at,job_id);
CREATE INDEX outstanding_root_jobs ON jobs(root_budget_id,job_id)
    WHERE job_admission_open(execution_state,settlement_state);

CREATE FUNCTION finish_budget_root_closure(root text) RETURNS void LANGUAGE sql AS $$
    UPDATE budget_roots b SET state='closed' FROM budget_root_closures c
    WHERE b.root_budget_id=root AND c.root_budget_id=b.root_budget_id AND b.state='closing' AND b.reserved=0
      AND NOT EXISTS(SELECT 1 FROM jobs j WHERE j.root_budget_id=root AND job_admission_open(j.execution_state,j.settlement_state))
$$;

CREATE FUNCTION budget_closure_after_job() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM finish_budget_root_closure(NEW.root_budget_id);
    RETURN NULL;
END $$;
CREATE TRIGGER finish_original_budget AFTER UPDATE OF execution_state,settlement_state ON jobs
FOR EACH ROW WHEN(job_admission_open(OLD.execution_state,OLD.settlement_state) AND NOT job_admission_open(NEW.execution_state,NEW.settlement_state))
EXECUTE FUNCTION budget_closure_after_job();

-- A settlement importer may publish the terminal Job before adjusting the root balance.
CREATE TRIGGER finish_zero_budget_balance AFTER UPDATE OF reserved ON budget_roots
FOR EACH ROW WHEN(NEW.state='closing' AND NEW.reserved=0 AND OLD.reserved<>NEW.reserved)
EXECUTE FUNCTION budget_closure_after_job();

CREATE FUNCTION require_open_job_budget() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM 1 FROM budget_roots WHERE root_budget_id=NEW.root_budget_id AND owner_id=NEW.owner_id AND state='active' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'job requires an active original budget' USING ERRCODE='OA102'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER require_open_job_budget BEFORE INSERT ON jobs FOR EACH ROW EXECUTE FUNCTION require_open_job_budget();

CREATE FUNCTION protect_requested_budget_closure() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS(SELECT 1 FROM budget_root_closures WHERE root_budget_id=OLD.root_budget_id) AND
        (NEW.state='active' OR OLD.state='closed' OR (NEW.state='closed' AND (NEW.reserved<>0 OR EXISTS(
            SELECT 1 FROM jobs WHERE root_budget_id=OLD.root_budget_id AND job_admission_open(execution_state,settlement_state))))) THEN
        RAISE EXCEPTION 'invalid budget retirement transition' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER protect_requested_budget_closure BEFORE UPDATE OF state ON budget_roots
FOR EACH ROW WHEN(OLD.state IS DISTINCT FROM NEW.state) EXECUTE FUNCTION protect_requested_budget_closure();
