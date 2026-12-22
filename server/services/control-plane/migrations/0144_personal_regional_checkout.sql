-- Optional regional test storefront. Only the exact approved sandbox SKU can
-- be opened. An unassigned account sees no regional offer. Legacy test
-- merchants keep their existing immutable catalogue until explicitly enrolled.
CREATE TABLE personal_test_merchants (
    merchant_id text PRIMARY KEY,
    entity_id text NOT NULL CHECK(entity_id ~ '^[a-zA-Z0-9_.:-]{1,128}$'),
    channel text NOT NULL CHECK(channel='stripe_test'),
    product text NOT NULL CHECK(product='hosted_inference'),
    active boolean NOT NULL DEFAULT false
);
CREATE TABLE personal_test_billing_regions (
    owner_id text NOT NULL REFERENCES users(personal_owner_id),
    merchant_id text NOT NULL REFERENCES personal_test_merchants,
    region text NOT NULL CHECK(region IN ('us','eu','cn','hk','jp','sg')),
    PRIMARY KEY(owner_id,merchant_id)
);
CREATE TABLE personal_test_tariffs (
    merchant_id text NOT NULL REFERENCES personal_test_merchants,
    offer_id text NOT NULL,
    sku text NOT NULL CHECK(sku ~ '^[A-Za-z0-9_.:-]{1,64}$'),
    region text NOT NULL,
    currency text NOT NULL,
    base_usd_minor bigint NOT NULL CHECK(base_usd_minor BETWEEN 1 AND 99999999),
    fx_source text NOT NULL CHECK(fx_source ~ '^[A-Za-z0-9_.:-]{1,64}$'),
    fx_num bigint NOT NULL CHECK(fx_num BETWEEN 1 AND 1000000000000),
    fx_den bigint NOT NULL CHECK(fx_den BETWEEN 1 AND 1000000000000),
    tax_minor bigint NOT NULL CHECK(tax_minor BETWEEN 0 AND 99999999),
    fx_fee_minor bigint NOT NULL CHECK(fx_fee_minor BETWEEN 0 AND 99999999),
    starts_unix bigint NOT NULL CHECK(starts_unix>=1),
    expires_unix bigint NOT NULL CHECK(expires_unix>starts_unix AND expires_unix<=starts_unix+86400),
    PRIMARY KEY(merchant_id,offer_id),
    FOREIGN KEY(merchant_id,offer_id) REFERENCES test_credit_offers(merchant_id,offer_id),
    CHECK ((region,currency) IN (('us','usd'),('eu','eur'),('cn','cny'),('hk','hkd'),('jp','jpy'),('sg','sgd'))),
    CHECK (currency<>'usd' OR (fx_num=fx_den AND fx_fee_minor=0))
);
CREATE TRIGGER immutable_personal_tariff BEFORE UPDATE OR DELETE ON personal_test_tariffs
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE FUNCTION personal_test_merchant_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='DELETE' OR (to_jsonb(NEW)-'active') IS DISTINCT FROM (to_jsonb(OLD)-'active') THEN
        RAISE EXCEPTION 'test merchant terms immutable' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_merchant_guard BEFORE UPDATE OR DELETE ON personal_test_merchants
    FOR EACH ROW EXECUTE FUNCTION personal_test_merchant_guard();

-- The exchange ratio maps USD cents to the destination's minor units.
-- Round a positive half unit upward exactly once before adding fees.
CREATE FUNCTION validate_personal_tariff() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM 1 FROM test_credit_offers f WHERE f.merchant_id=NEW.merchant_id
      AND f.offer_id=NEW.offer_id AND f.currency=NEW.currency
      AND f.amount_minor=div(2*NEW.base_usd_minor::numeric*NEW.fx_num+NEW.fx_den,2*NEW.fx_den)
                        +NEW.tax_minor+NEW.fx_fee_minor
      AND NOT EXISTS(SELECT FROM test_checkout_orders o WHERE o.merchant_id=f.merchant_id AND o.offer_id=f.offer_id)
      FOR SHARE OF f;
    IF NOT FOUND THEN RAISE EXCEPTION 'inconsistent or previously sold rate' USING ERRCODE='23514'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_tariff_guard BEFORE INSERT ON personal_test_tariffs
    FOR EACH ROW EXECUTE FUNCTION validate_personal_tariff();

CREATE VIEW personal_test_price_terms AS
    SELECT t.merchant_id,t.offer_id,t.region,t.starts_unix,t.expires_unix,m.active,
           jsonb_build_object('region',t.region,'sku',t.sku,'entity_id',m.entity_id,'channel',m.channel,
              'product',m.product,'base_usd_minor',t.base_usd_minor::text,'fx_source',t.fx_source,
              'fx_num',t.fx_num::text,'fx_den',t.fx_den::text,'tax_minor',t.tax_minor::text,
              'fx_fee_minor',t.fx_fee_minor::text,'starts_unix',t.starts_unix::text,'expires_unix',t.expires_unix::text) AS terms
    FROM personal_test_tariffs t JOIN personal_test_merchants m USING(merchant_id);

-- Preserve the quote actually approved. Never join historical orders to a
-- buyer's current region, a replacement exchange rate or an active catalogue.
ALTER TABLE test_checkout_orders ADD COLUMN personal_terms jsonb;
CREATE FUNCTION personal_checkout_terms_guard() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE terms jsonb; enabled boolean;
BEGIN
    IF TG_OP='UPDATE' AND NOT (OLD.state='created' AND NEW.state='dispatching') THEN RETURN NEW; END IF;
    SELECT active INTO enabled FROM personal_test_merchants WHERE merchant_id=NEW.merchant_id FOR SHARE;
    IF NOT FOUND THEN
        IF NEW.personal_terms IS NOT NULL THEN RAISE EXCEPTION 'unknown merchant terms' USING ERRCODE='OP504'; END IF;
        RETURN NEW;
    END IF;
    IF NOT enabled THEN RAISE EXCEPTION 'test channel disabled' USING ERRCODE='OP504'; END IF;
    PERFORM 1 FROM personal_test_billing_regions WHERE owner_id=NEW.owner_id AND merchant_id=NEW.merchant_id FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'billing region required' USING ERRCODE='OP504'; END IF;
    SELECT t.terms INTO terms FROM personal_test_price_terms t
       JOIN personal_test_billing_regions b USING(merchant_id,region)
       WHERE t.merchant_id=NEW.merchant_id AND b.owner_id=NEW.owner_id AND t.offer_id=NEW.offer_id
          AND t.starts_unix<=extract(epoch FROM clock_timestamp()) AND extract(epoch FROM clock_timestamp())<t.expires_unix;
    IF NOT FOUND OR NEW.personal_terms IS DISTINCT FROM terms THEN
        RAISE EXCEPTION 'test quote not current' USING ERRCODE='OP504';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_checkout_terms BEFORE INSERT OR UPDATE OF state ON test_checkout_orders
    FOR EACH ROW EXECUTE FUNCTION personal_checkout_terms_guard();

CREATE INDEX personal_test_tariff_catalog ON personal_test_tariffs(merchant_id,region,expires_unix);
