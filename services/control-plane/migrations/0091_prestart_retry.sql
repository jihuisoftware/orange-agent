-- An existing job has at most one attempt before this migration.
ALTER TABLE worker_execution_attempts
  ADD COLUMN attempt_number smallint NOT NULL DEFAULT 1 CHECK(attempt_number BETWEEN 1 AND 3),
  ADD COLUMN replaces_attempt_id text UNIQUE REFERENCES worker_execution_attempts(attempt_id),
  ADD COLUMN prestart_outcome text CHECK(prestart_outcome IN ('retry_capacity','capacity_exhausted','invalid_configuration')),
  ADD COLUMN retry_after timestamptz,
  DROP CONSTRAINT worker_execution_attempts_job_id_key,
  ADD UNIQUE(job_id,attempt_number),
  ADD CHECK ((attempt_number=1)=(replaces_attempt_id IS NULL)),
  ADD CHECK ((retry_after IS NOT NULL)=(prestart_outcome IS NOT DISTINCT FROM 'retry_capacity')),
  ADD CHECK (prestart_outcome IS NULL OR
    (state='rejected' AND rejection_receipt_id IS NOT NULL AND ack_digest IS NOT NULL
      AND start_budget_ms IS NULL AND broker_grant_id IS NULL AND
      ((prestart_outcome='retry_capacity' AND rejection_result=2 AND attempt_number<3)
        OR (prestart_outcome='capacity_exhausted' AND rejection_result=2 AND attempt_number=3)
        OR (prestart_outcome='invalid_configuration' AND rejection_result=3))));

CREATE UNIQUE INDEX worker_one_possible_start_per_job ON worker_execution_attempts(job_id) WHERE state<>'rejected';
CREATE INDEX worker_pending_retry ON worker_execution_attempts(node_id,retry_after) WHERE prestart_outcome='retry_capacity';
CREATE INDEX worker_terminal_prestart ON worker_execution_attempts(job_id) WHERE prestart_outcome IN ('capacity_exhausted','invalid_configuration');

CREATE FUNCTION check_worker_attempt_predecessor() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE prior worker_execution_attempts%ROWTYPE;
BEGIN
    SELECT * INTO STRICT prior FROM worker_execution_attempts WHERE attempt_id=NEW.replaces_attempt_id FOR UPDATE;
    IF NEW.job_id<>prior.job_id OR NEW.node_id<>prior.node_id OR prior.prestart_outcome IS DISTINCT FROM 'retry_capacity'
       OR prior.retry_after>clock_timestamp() OR prior.attempt_number>=3 THEN
        RAISE EXCEPTION 'invalid pre-start retry' USING ERRCODE='23514';
    END IF;
    NEW.attempt_number := prior.attempt_number+1;
    RETURN NEW;
END $$;
CREATE TRIGGER check_worker_attempt_predecessor BEFORE INSERT ON worker_execution_attempts
    FOR EACH ROW WHEN (NEW.replaces_attempt_id IS NOT NULL) EXECUTE FUNCTION check_worker_attempt_predecessor();

CREATE FUNCTION protect_worker_attempt_predecessor() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF ROW(NEW.job_id,NEW.node_id,NEW.attempt_number,NEW.replaces_attempt_id)
       IS DISTINCT FROM ROW(OLD.job_id,OLD.node_id,OLD.attempt_number,OLD.replaces_attempt_id)
       OR (OLD.prestart_outcome IS NOT NULL AND ROW(NEW.prestart_outcome,NEW.retry_after)
          IS DISTINCT FROM ROW(OLD.prestart_outcome,OLD.retry_after)) THEN
        RAISE EXCEPTION 'immutable attempt retry history' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER protect_worker_attempt_predecessor BEFORE UPDATE ON worker_execution_attempts
    FOR EACH ROW EXECUTE FUNCTION protect_worker_attempt_predecessor();

CREATE VIEW worker_ready_prestart_retries AS
    SELECT a.job_id,a.node_id,a.attempt_id FROM worker_execution_attempts a JOIN jobs j USING(job_id)
    WHERE j.execution_state='queued' AND j.settlement_state='pending' AND a.prestart_outcome='retry_capacity' AND a.retry_after<=statement_timestamp()
      AND NOT EXISTS (SELECT 1 FROM worker_execution_attempts n WHERE n.replaces_attempt_id=a.attempt_id);

CREATE TABLE worker_prestart_settlements (
    job_id text PRIMARY KEY REFERENCES jobs(job_id),
    attempt_id text NOT NULL UNIQUE REFERENCES worker_execution_attempts(attempt_id),
    transaction_id text NOT NULL UNIQUE REFERENCES ledger_transactions(transaction_id)
);
CREATE TRIGGER immutable_prestart_settlement BEFORE UPDATE OR DELETE ON worker_prestart_settlements
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

CREATE FUNCTION check_prestart_settlement() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM jobs j JOIN worker_execution_attempts a USING(job_id)
        JOIN ledger_transactions t ON t.owner_id=j.owner_id AND t.business_key='release:'||j.job_id
        WHERE j.job_id=NEW.job_id AND a.attempt_id=NEW.attempt_id AND t.transaction_id=NEW.transaction_id
        AND a.prestart_outcome IN ('capacity_exhausted','invalid_configuration')
        AND j.execution_state='failed' AND j.settlement_state='settled' AND j.charge=0
    ) THEN
        RAISE EXCEPTION 'pre-start settlement facts do not match' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER check_prestart_settlement BEFORE INSERT ON worker_prestart_settlements
    FOR EACH ROW EXECUTE FUNCTION check_prestart_settlement();
