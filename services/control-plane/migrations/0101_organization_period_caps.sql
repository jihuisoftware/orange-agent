-- A policy starts counting from reconciled original-month facts when an owner first sets it.
CREATE TABLE organization_compute_period_caps (
    organization_id text NOT NULL REFERENCES organizations(organization_id),
    period text NOT NULL CHECK(period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$' AND left(period,4)<>'0000'),
    limit_amount bigint CHECK(limit_amount>=0),
    consumed numeric CHECK(consumed>=0 AND consumed<=limit_amount),
    revision bigint NOT NULL DEFAULT 0 CHECK(revision>=0),
    fence bigint NOT NULL DEFAULT 0 CHECK(fence>=0),
    PRIMARY KEY (organization_id,period),
    CHECK ((limit_amount IS NULL AND consumed IS NULL AND revision=0)
        OR (limit_amount IS NOT NULL AND consumed IS NOT NULL AND revision>0))
);

-- Both old writers and new policy transactions update the same row. A waiter with a stale
-- repeatable-read snapshot must abort rather than creating capacity using obsolete facts.
CREATE FUNCTION lock_organization_compute_period(org text,month_id text) RETURNS void LANGUAGE sql AS $$
    INSERT INTO organization_compute_period_caps AS cap(organization_id,period) VALUES(org,month_id)
    ON CONFLICT (organization_id,period) DO UPDATE SET fence=cap.fence+1
$$;

CREATE FUNCTION charge_period_reservation() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE month_id text; maximum bigint; hold bigint;
BEGIN
    IF NOT EXISTS(SELECT 1 FROM organizations WHERE organization_id=NEW.owner_id) THEN RETURN NULL; END IF;
    month_id:=to_char(NEW.created_at AT TIME ZONE 'UTC','YYYY-MM');
    PERFORM lock_organization_compute_period(NEW.owner_id,month_id);
    SELECT limit_amount INTO STRICT maximum FROM organization_compute_period_caps
        WHERE organization_id=NEW.owner_id AND period=month_id;
    IF maximum IS NULL THEN RETURN NULL; END IF;
    SELECT reserved INTO STRICT hold FROM jobs WHERE job_id=substr(NEW.business_key,9) AND owner_id=NEW.owner_id AND settlement_state='pending';
    UPDATE organization_compute_period_caps SET consumed=consumed+hold
        WHERE organization_id=NEW.owner_id AND period=month_id AND consumed+hold<=maximum;
    IF NOT FOUND THEN RAISE EXCEPTION 'organization period budget exceeded' USING ERRCODE='OA101'; END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER charge_period_reservation AFTER INSERT ON ledger_transactions
FOR EACH ROW WHEN (NEW.business_key LIKE 'reserve:%') EXECUTE FUNCTION charge_period_reservation();

CREATE FUNCTION close_period_reservation() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE month_id text; maximum bigint; actual bigint;
BEGIN
    IF NOT EXISTS(SELECT 1 FROM organizations WHERE organization_id=OLD.owner_id) THEN RETURN NULL; END IF;
    SELECT to_char(created_at AT TIME ZONE 'UTC','YYYY-MM') INTO month_id FROM ledger_transactions
        WHERE business_key='reserve:'||OLD.job_id AND owner_id=OLD.owner_id;
    IF NOT FOUND THEN RETURN NULL; END IF;
    PERFORM lock_organization_compute_period(OLD.owner_id,month_id);
    SELECT limit_amount INTO STRICT maximum FROM organization_compute_period_caps
        WHERE organization_id=OLD.owner_id AND period=month_id;
    IF maximum IS NULL THEN RETURN NULL; END IF;
    actual:=NEW.charge;
    IF actual IS NULL OR actual>OLD.reserved OR (actual>0 AND NOT EXISTS(
        SELECT 1 FROM job_settlements s JOIN ledger_transactions t USING(transaction_id)
        WHERE s.job_id=OLD.job_id AND s.charge=actual AND t.owner_id=OLD.owner_id AND t.business_key='settle:'||OLD.job_id)) THEN
        RAISE EXCEPTION 'unconfirmed final organization charge' USING ERRCODE='23514';
    END IF;
    UPDATE organization_compute_period_caps SET consumed=consumed-(OLD.reserved::numeric-actual)
        WHERE organization_id=OLD.owner_id AND period=month_id;
    RETURN NULL;
END $$;
CREATE TRIGGER close_period_reservation AFTER UPDATE OF settlement_state ON jobs
FOR EACH ROW WHEN(OLD.settlement_state='pending' AND NEW.settlement_state IN ('settled','reversed'))
EXECUTE FUNCTION close_period_reservation();
