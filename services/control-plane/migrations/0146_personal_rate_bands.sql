-- An owner can explicitly opt into a pair of already reviewed paid rates.
-- Never synthesize a new price, inherit a public rate for a friend or
-- convert zero to paid. Both price versions and their ordering are immutable.
ALTER TABLE personal_invites ADD COLUMN peak_price text REFERENCES text_prices,
    ADD CHECK(peak_price IS NULL OR (price_pin IS NOT NULL AND NOT allow_free AND listing_id IS NULL));
ALTER TABLE personal_listings ADD COLUMN peak_price text REFERENCES text_prices,
    ADD CHECK(peak_price IS NULL OR (price_pin IS NOT NULL AND NOT allow_free));

CREATE FUNCTION validate_personal_rate_pair() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.peak_price IS NULL THEN RETURN NEW; END IF;
    PERFORM 1 FROM text_prices a JOIN text_prices b USING(node_id,execution_profile_id,meter_profile_digest)
    WHERE a.node_id=NEW.node_id AND a.price_version=NEW.price_pin AND b.price_version=NEW.peak_price
      AND a.enabled AND b.enabled AND a.fee_bps=b.fee_bps AND a.output_limit=b.output_limit
      AND a.admission='development_only' AND b.admission='development_only'
      AND (a.input_price>0 OR a.output_price>0)
      AND a.input_price<=b.input_price AND a.output_price<=b.output_price
      AND (a.input_price<b.input_price OR a.output_price<b.output_price)
      AND provider_rate_allows(b.node_id,b.execution_profile_id,'text',b.input_price,b.output_price,b.fee_bps)
      FOR SHARE OF a,b;
    IF NOT FOUND THEN RAISE EXCEPTION 'incompatible personal rate pair' USING ERRCODE='OP501'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_invite_pair BEFORE INSERT ON personal_invites
    FOR EACH ROW EXECUTE FUNCTION validate_personal_rate_pair();
CREATE TRIGGER personal_listing_pair BEFORE INSERT ON personal_listings
    FOR EACH ROW EXECUTE FUNCTION validate_personal_rate_pair();

CREATE INDEX personal_paid_delivery_time ON job_settlements(provider_owner_id,settled_at DESC) WHERE charge>0;

-- Count at most three committed paid deliveries for the same seller, node
-- and reviewed execution profile. Idle capacity uses the lower rate.
CREATE FUNCTION current_personal_rate(base text,peak text,observed timestamptz)
RETURNS text LANGUAGE plpgsql STABLE AS $$
DECLARE tariff record; recent integer;
BEGIN
    IF peak IS NULL THEN RETURN base; END IF;
    SELECT a.node_id,a.execution_profile_id,n.owner_id INTO tariff
      FROM text_prices a JOIN text_prices b USING(node_id,execution_profile_id,meter_profile_digest)
      JOIN nodes n ON n.node_id=a.node_id
     WHERE a.price_version=base AND b.price_version=peak AND a.enabled AND b.enabled
       AND provider_rate_allows(a.node_id,a.execution_profile_id,'text',a.input_price,a.output_price,a.fee_bps)
       AND provider_rate_allows(b.node_id,b.execution_profile_id,'text',b.input_price,b.output_price,b.fee_bps);
    IF NOT FOUND THEN RETURN NULL; END IF;
    SELECT count(*) INTO recent FROM (
        SELECT 1 FROM job_settlements s
         JOIN personal_trial_holds h ON h.job_id=s.job_id
         JOIN quote_execution_plans p ON p.quote_id=h.quote_id
         WHERE s.provider_owner_id=tariff.owner_id AND s.charge>0 AND h.charge=s.charge
           AND s.settled_at>observed-interval '15 minutes' AND s.settled_at<=observed
           AND p.target_node_id=tariff.node_id AND p.execution_profile_id=tariff.execution_profile_id
         LIMIT 3
    ) delivered;
    RETURN CASE WHEN recent>=3 THEN peak ELSE base END;
END $$;

CREATE FUNCTION check_personal_source_rate(review_id text,friend uuid,public_id uuid)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE pin text; peak text; free boolean; review record; listing uuid;
BEGIN
    SELECT r.offer_id,m.price_version,m.input_price=0 AND m.output_price=0 AS zero_rate
      INTO STRICT review FROM personal_text_reviews r JOIN quote_metering m USING(quote_id)
      WHERE r.quote_id=review_id;
    listing:=public_id;
    IF friend IS NOT NULL THEN
        SELECT i.price_pin,i.peak_price,i.allow_free,i.listing_id INTO STRICT pin,peak,free,listing
           FROM personal_invites i WHERE i.invite_id=friend;
    END IF;
    IF listing IS NOT NULL THEN
        SELECT l.price_pin,l.peak_price,l.allow_free INTO STRICT pin,peak,free
           FROM personal_listings l WHERE l.listing_id=listing;
    END IF;
    IF peak IS NOT NULL THEN
        PERFORM 1 FROM text_prices WHERE price_version IN (pin,peak) ORDER BY price_version FOR SHARE;
    END IF;
    IF free IS DISTINCT FROM review.zero_rate OR
       (pin IS NOT NULL AND (review.offer_id IS NULL OR
        current_personal_rate(pin,peak,clock_timestamp()) IS DISTINCT FROM review.price_version)) THEN
        RAISE EXCEPTION 'source rate changed' USING ERRCODE='OP501';
    END IF;
END $$;
CREATE OR REPLACE FUNCTION guard_personal_quote_rate() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM check_personal_source_rate(NEW.quote_id,NEW.invite_id,NEW.listing_id);
    RETURN NEW;
END $$;

-- Fired inside the job transaction. If the reviewed band has changed since
-- consent, undo the entire reservation. Already accepted jobs never reprice.
CREATE FUNCTION personal_current_rate_on_hold() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM check_personal_source_rate(NEW.quote_id,NEW.invite_id,NEW.listing_id);
    RETURN NEW;
END $$;
CREATE TRIGGER personal_current_rate BEFORE INSERT ON personal_trial_holds
    FOR EACH ROW EXECUTE FUNCTION personal_current_rate_on_hold();
