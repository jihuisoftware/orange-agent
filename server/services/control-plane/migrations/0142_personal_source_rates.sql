-- A zero rate is opt-in for one immutable grant or listing. Missing prices
-- are never interpreted as free. Historical unpinned sources stay paid-only.
ALTER TABLE personal_invites
    ADD COLUMN price_pin text REFERENCES text_prices,
    ADD COLUMN allow_free boolean NOT NULL DEFAULT false,
    DROP CONSTRAINT personal_invites_max_credits_check,
    ADD CHECK((allow_free AND max_credits=0 AND price_pin IS NOT NULL AND listing_id IS NULL)
          OR (NOT allow_free AND max_credits BETWEEN 1 AND 1000000000000));
ALTER TABLE personal_listings
    ADD COLUMN price_pin text REFERENCES text_prices,
    ADD COLUMN allow_free boolean NOT NULL DEFAULT false,
    DROP CONSTRAINT personal_listings_max_credits_check,
    ADD CHECK((allow_free AND max_credits=0 AND price_pin IS NOT NULL)
          OR (NOT allow_free AND max_credits BETWEEN 1 AND 1000000000000));

CREATE FUNCTION personal_rate_on_creation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.price_pin IS NOT NULL THEN
        PERFORM 1 FROM text_prices p WHERE p.node_id=NEW.node_id AND p.price_version=NEW.price_pin
          AND p.admission='development_only' AND p.enabled
          AND NEW.allow_free=(p.input_price=0 AND p.output_price=0)
          AND provider_rate_allows(p.node_id,p.execution_profile_id,'text',p.input_price,p.output_price,p.fee_bps)
          FOR SHARE OF p;
        IF NOT FOUND THEN RAISE EXCEPTION 'invalid source rate' USING ERRCODE='OP501'; END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_friend_price BEFORE INSERT ON personal_invites
    FOR EACH ROW EXECUTE FUNCTION personal_rate_on_creation();
CREATE TRIGGER personal_listing_price BEFORE INSERT ON personal_listings
    FOR EACH ROW EXECUTE FUNCTION personal_rate_on_creation();

-- The catalogue must still be usable with zero balance and a zero quota in
-- credits. Jobs, device readiness and original permissions remain mandatory.
CREATE FUNCTION personal_free_candidate(subject_id text,target text,rate text)
RETURNS boolean LANGUAGE sql VOLATILE AS $$
    SELECT EXISTS(SELECT FROM personal_invites i WHERE i.node_id=target AND i.buyer=subject_id
        AND i.listing_id IS NULL AND i.allow_free AND i.price_pin=rate AND i.used_jobs<i.max_jobs
        AND personal_invitation_live(i.invite_id,subject_id,target))
      OR EXISTS(SELECT FROM personal_listings l WHERE l.node_id=target AND l.allow_free
        AND l.price_pin=rate AND l.used_jobs<l.max_jobs AND personal_listing_live(l.listing_id,subject_id,target)
        AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.listing_id=l.listing_id
                             AND i.buyer=subject_id AND i.revoked_at IS NOT NULL))
$$;

-- The approval contains the source and price revision. Reject a different
-- revision even via a legacy client trying a raw catalogue price.
CREATE FUNCTION guard_personal_quote_rate() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE pin text; free boolean; review record; listing uuid;
BEGIN
    SELECT r.offer_id,m.price_version,m.input_price=0 AND m.output_price=0 AS zero_rate
      INTO STRICT review FROM personal_text_reviews r JOIN quote_metering m USING(quote_id)
      WHERE r.quote_id=NEW.quote_id;
    listing:=NEW.listing_id;
    IF NEW.invite_id IS NOT NULL THEN
        SELECT i.price_pin,i.allow_free,i.listing_id INTO STRICT pin,free,listing
           FROM personal_invites i WHERE i.invite_id=NEW.invite_id;
    END IF;
    IF listing IS NOT NULL THEN
        SELECT l.price_pin,l.allow_free INTO STRICT pin,free
           FROM personal_listings l WHERE l.listing_id=listing;
    END IF;
    IF free IS DISTINCT FROM review.zero_rate OR
       (pin IS NOT NULL AND (review.offer_id IS NULL OR pin<>review.price_version)) THEN
        RAISE EXCEPTION 'unapproved source rate' USING ERRCODE='OP501';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_quote_rate BEFORE INSERT ON personal_trial_quotes
    FOR EACH ROW EXECUTE FUNCTION guard_personal_quote_rate();

-- A zero reservation still has one usage receipt, the same exclusive CPU
-- slot, the same two approvals and all normal start/cleanup fences.
DROP TRIGGER personal_trial_booking ON jobs;
CREATE TRIGGER personal_trial_booking AFTER INSERT ON jobs
    FOR EACH ROW WHEN (NEW.reserved>0) EXECUTE FUNCTION book_personal_trial();
CREATE FUNCTION book_free_personal_job() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE r personal_text_reviews%ROWTYPE; target text;
BEGIN
    PERFORM 1 FROM personal_trial FOR SHARE;
    IF NOT FOUND THEN RETURN NEW; END IF;
    SELECT x.* INTO r FROM personal_text_reviews x JOIN personal_trial_quotes t USING(quote_id)
      JOIN quote_metering m USING(quote_id) WHERE x.quote_id=NEW.quote_id AND x.offer_id IS NOT NULL
       AND m.input_price=0 AND m.output_price=0 AND m.requester_id=NEW.submitting_user_id
       AND m.owner_id=NEW.owner_id;
    IF NOT FOUND OR NEW.held_gift<>0 OR NEW.held_earned<>0 OR NEW.held_purchased<>0 THEN
        RAISE EXCEPTION 'missing free grant' USING ERRCODE='OP501';
    END IF;
    SELECT target_node_id INTO STRICT target FROM quote_execution_plans WHERE quote_id=NEW.quote_id;
    PERFORM 1 FROM nodes WHERE node_id=target FOR UPDATE;
    IF r.friend_id IS NOT NULL THEN
        UPDATE personal_invites SET used_jobs=used_jobs+1 WHERE invite_id=r.friend_id AND allow_free
            AND buyer=NEW.owner_id AND revoked_at IS NULL AND used_jobs<max_jobs;
    ELSE
        PERFORM 1 FROM personal_listings WHERE listing_id=r.listing_id AND allow_free
            AND stopped IS NULL AND used_jobs<max_jobs FOR UPDATE;
    END IF;
    IF NOT FOUND OR NOT personal_selection_live(r,NEW.owner_id,target)
       OR EXISTS(SELECT FROM worker_execution_attempts WHERE node_id=target AND state IN ('offered','started','unknown'))
       OR EXISTS(SELECT FROM quote_execution_plans p JOIN jobs j USING(quote_id)
              WHERE p.target_node_id=target AND j.job_id<>NEW.job_id AND j.settlement_state='pending') THEN
        RAISE EXCEPTION 'free source unavailable' USING ERRCODE='OP501';
    END IF;
    INSERT INTO personal_selected_slots VALUES(target,NEW.job_id) ON CONFLICT DO NOTHING;
    IF NOT FOUND THEN RAISE EXCEPTION 'personal node occupied' USING ERRCODE='OP501'; END IF;
    INSERT INTO personal_trial_holds(job_id,quote_id,invite_id,listing_id,amount)
        VALUES(NEW.job_id,NEW.quote_id,r.friend_id,r.listing_id,0);
    RETURN NEW;
END $$;
CREATE TRIGGER personal_free_booking AFTER INSERT ON jobs
    FOR EACH ROW WHEN (NEW.reserved=0) EXECUTE FUNCTION book_free_personal_job();
