-- Existing sandbox deployments retain the official rate. The singleton's
-- immutability and empty-ledger activation triggers also cover this column.
ALTER TABLE personal_usd_sandbox ADD COLUMN market_fee_bps smallint NOT NULL
    DEFAULT 500 CHECK (market_fee_bps IN (0, 500));

CREATE OR REPLACE FUNCTION check_usd_price() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE expected integer;
BEGIN
    SELECT market_fee_bps INTO expected FROM personal_usd_sandbox;
    IF NOT FOUND THEN RETURN NEW; END IF;
    IF TG_TABLE_NAME IN ('text_prices','quote_metering') THEN
        IF NEW.input_price=0 AND NEW.output_price=0 THEN expected := 0; END IF;
    END IF;
    IF NEW.fee_bps IS NULL THEN NEW.fee_bps := expected; END IF;
    IF NEW.fee_bps <> expected THEN
        RAISE EXCEPTION 'incorrect USD market fee' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
