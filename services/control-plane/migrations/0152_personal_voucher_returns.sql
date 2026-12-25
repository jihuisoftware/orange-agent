-- A voucher sale has its own immutable receipt. There is no card number,
-- external transfer destination or merchant checkout in this channel.
CREATE TABLE personal_voucher_voids (
    voucher_id uuid PRIMARY KEY REFERENCES personal_vouchers,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE TABLE personal_voucher_returns (
    request_id uuid PRIMARY KEY,
    voucher_id uuid NOT NULL REFERENCES personal_voucher_redemptions,
    usd_cents bigint NOT NULL CHECK (usd_cents BETWEEN 1 AND 10000),
    maker name NOT NULL DEFAULT session_user,
    hold_transaction text NOT NULL UNIQUE REFERENCES ledger_transactions,
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX voucher_return_history ON personal_voucher_returns(voucher_id, requested_at);

CREATE TABLE personal_voucher_return_receipts (
    request_id uuid PRIMARY KEY REFERENCES personal_voucher_returns,
    outcome text NOT NULL CHECK (outcome IN ('succeeded','failed')),
    reference text NOT NULL UNIQUE CHECK (reference ~ '^[A-Za-z0-9_-]{1,96}$'),
    checker name NOT NULL DEFAULT session_user,
    final_transaction text NOT NULL UNIQUE REFERENCES ledger_transactions,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE FUNCTION check_voucher_return_principals() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_TABLE_NAME='personal_voucher_returns' THEN
        NEW.maker := session_user;
        RETURN NEW;
    END IF;
    NEW.checker := session_user;
    IF EXISTS (SELECT FROM personal_voucher_returns WHERE request_id=NEW.request_id AND maker=NEW.checker) THEN
        RAISE EXCEPTION 'independent voucher review required' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER bind_voucher_maker BEFORE INSERT ON personal_voucher_returns
    FOR EACH ROW EXECUTE FUNCTION check_voucher_return_principals();
CREATE TRIGGER independent_voucher_review BEFORE INSERT ON personal_voucher_return_receipts
    FOR EACH ROW EXECUTE FUNCTION check_voucher_return_principals();

CREATE TRIGGER immutable_voucher_void BEFORE UPDATE OR DELETE ON personal_voucher_voids
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE TRIGGER immutable_voucher_return BEFORE UPDATE OR DELETE ON personal_voucher_returns
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE TRIGGER immutable_voucher_return_receipt BEFORE UPDATE OR DELETE ON personal_voucher_return_receipts
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
