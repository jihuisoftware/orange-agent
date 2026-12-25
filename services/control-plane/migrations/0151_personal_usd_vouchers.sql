-- The unit is fixed before the first account is created. No reinterpretation of
-- balances, historical authorizations or outstanding orders is permitted.
CREATE TABLE personal_usd_sandbox (
    singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
    unit text NOT NULL DEFAULT 'usd-micro-v1' CHECK (unit = 'usd-micro-v1')
);
CREATE TRIGGER no_truncate_usd_profile BEFORE TRUNCATE ON personal_usd_sandbox
    FOR EACH STATEMENT EXECUTE FUNCTION forbid_ledger_mutation();
CREATE TRIGGER immutable_usd_profile BEFORE UPDATE OR DELETE ON personal_usd_sandbox
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

CREATE FUNCTION require_empty_usd_ledger() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    LOCK TABLE owners, text_prices, transcription_prices, test_credit_offers, personal_trial
        IN SHARE ROW EXCLUSIVE MODE;
    IF EXISTS(SELECT FROM owners) OR EXISTS(SELECT FROM text_prices)
       OR EXISTS(SELECT FROM transcription_prices) OR EXISTS(SELECT FROM test_credit_offers)
       OR EXISTS(SELECT FROM personal_trial) THEN
        RAISE EXCEPTION 'USD sandbox requires an unused database' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER usd_profile_activation BEFORE INSERT ON personal_usd_sandbox
    FOR EACH ROW EXECUTE FUNCTION require_empty_usd_ledger();

-- Check the catalogue AND its immutable quote snapshot, including direct
-- imports. A paid official offer must lock 500 bps before matching.
CREATE FUNCTION check_usd_price() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE expected integer := 500;
BEGIN
    IF NOT EXISTS(SELECT FROM personal_usd_sandbox) THEN RETURN NEW; END IF;
    IF TG_TABLE_NAME IN ('text_prices','quote_metering') THEN
        IF NEW.input_price=0 AND NEW.output_price=0 THEN expected := 0; END IF;
    END IF;
    IF NEW.fee_bps IS NULL THEN NEW.fee_bps := expected; END IF;
    IF NEW.fee_bps <> expected THEN
        RAISE EXCEPTION 'incorrect USD market fee' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER usd_text_price BEFORE INSERT ON text_prices
    FOR EACH ROW EXECUTE FUNCTION check_usd_price();
CREATE TRIGGER usd_text_quote BEFORE INSERT ON quote_metering
    FOR EACH ROW EXECUTE FUNCTION check_usd_price();
CREATE TRIGGER usd_audio_price BEFORE INSERT ON transcription_prices
    FOR EACH ROW EXECUTE FUNCTION check_usd_price();
CREATE TRIGGER usd_audio_quote BEFORE INSERT ON transcription_quote_terms
    FOR EACH ROW EXECUTE FUNCTION check_usd_price();

CREATE FUNCTION check_usd_pack() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS(SELECT FROM personal_usd_sandbox) AND
       (NEW.currency <> 'usd' OR NEW.microcredits <> NEW.amount_minor::numeric * 10000) THEN
        RAISE EXCEPTION 'expected USD cents and matching microdollars' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
-- No tax or FX amount may silently turn into additional spendable credit.
CREATE FUNCTION check_usd_tariff() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS(SELECT FROM personal_usd_sandbox) AND
       (NEW.currency <> 'usd' OR NEW.tax_minor <> 0 OR NEW.fx_fee_minor <> 0) THEN
        RAISE EXCEPTION 'USD sandbox supports face-value packs only' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER usd_tariff BEFORE INSERT ON personal_test_tariffs
    FOR EACH ROW EXECUTE FUNCTION check_usd_tariff();
CREATE TRIGGER usd_offer BEFORE INSERT ON test_credit_offers
    FOR EACH ROW EXECUTE FUNCTION check_usd_pack();
CREATE TRIGGER usd_fulfillment BEFORE INSERT ON test_credit_fulfillments
    FOR EACH ROW EXECUTE FUNCTION check_usd_pack();

-- Issue, activate and redeem are separate immutable facts. No plaintext codes.
CREATE TABLE personal_vouchers (
    voucher_id uuid PRIMARY KEY,
    sandbox boolean NOT NULL DEFAULT true REFERENCES personal_usd_sandbox(singleton),
    code_digest text NOT NULL UNIQUE CHECK (code_digest ~ '^[0-9a-f]{64}$'),
    batch text NOT NULL CHECK (batch ~ '^[A-Za-z0-9_-]{1,64}$'),
    kind text NOT NULL CHECK (kind IN ('gift','purchased')),
    usd_micros bigint NOT NULL CHECK (usd_micros IN (5000000,10000000,20000000,50000000,100000000)),
    issued_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE personal_voucher_activations (
    voucher_id uuid PRIMARY KEY REFERENCES personal_vouchers,
    sale_ref text NOT NULL UNIQUE CHECK (sale_ref ~ '^[A-Za-z0-9_-]{1,96}$'),
    channel_cost_micros bigint NOT NULL CHECK (channel_cost_micros BETWEEN 0 AND 100000000),
    activated_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TABLE personal_voucher_redemptions (
    voucher_id uuid PRIMARY KEY REFERENCES personal_voucher_activations,
    owner_id text NOT NULL REFERENCES users(personal_owner_id),
    transaction_id text NOT NULL UNIQUE REFERENCES ledger_transactions,
    redeemed_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    lot_id text GENERATED ALWAYS AS ('voucher:' || voucher_id::text) STORED UNIQUE
);
CREATE TRIGGER immutable_voucher BEFORE UPDATE OR DELETE ON personal_vouchers
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE TRIGGER immutable_voucher_activation BEFORE UPDATE OR DELETE ON personal_voucher_activations
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE TRIGGER immutable_voucher_redemption BEFORE UPDATE OR DELETE ON personal_voucher_redemptions
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

-- Reuse FIFO lot allocation, without inventing Stripe payment evidence.
-- A voucher lot is never eligible for a merchant refund.
ALTER TABLE test_purchase_lots
    DROP CONSTRAINT test_purchase_lots_order_id_fkey,
    ADD COLUMN checkout_origin text GENERATED ALWAYS AS
        (CASE WHEN NOT starts_with(order_id,'voucher:') THEN order_id END) STORED
        REFERENCES test_credit_fulfillments(order_id),
    ADD COLUMN voucher_origin text GENERATED ALWAYS AS
        (CASE WHEN starts_with(order_id,'voucher:') THEN order_id END) STORED
        REFERENCES personal_voucher_redemptions(lot_id);
