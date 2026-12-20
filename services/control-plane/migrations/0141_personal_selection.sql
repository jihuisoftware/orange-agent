-- Explicit personal selections never create a personal_invites row. Historical
-- listings with derived trial invitations remain readable and settle as before.
ALTER TABLE personal_trial ADD COLUMN epoch bigint NOT NULL DEFAULT 1 CHECK(epoch>0),
    ADD COLUMN sandbox_funds boolean NOT NULL DEFAULT false;
CREATE FUNCTION advance_personal_epoch() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.sandbox_funds<>OLD.sandbox_funds THEN
        RAISE EXCEPTION 'funding profile fixed at trial creation' USING ERRCODE='OP501';
    END IF;
    NEW.epoch:=OLD.epoch + (NEW.paused<>OLD.paused OR NEW.ends_at<>OLD.ends_at)::int;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_epoch BEFORE UPDATE ON personal_trial
    FOR EACH ROW EXECUTE FUNCTION advance_personal_epoch();

ALTER TABLE personal_text_reviews
    ADD COLUMN offer_id text CHECK(offer_id ~ '^[0-9a-f]{64}$'),
    ADD COLUMN friend_id uuid REFERENCES personal_invites,
    ADD COLUMN listing_id uuid REFERENCES personal_listings,
    ADD COLUMN policy_epoch bigint CHECK(policy_epoch>0),
    ADD COLUMN trial_epoch bigint CHECK(trial_epoch>0),
    ADD COLUMN offer_until bigint CHECK(offer_until>0),
    ADD CHECK((offer_id IS NULL AND num_nonnulls(friend_id,listing_id,policy_epoch,trial_epoch,offer_until)=0)
       OR (offer_id IS NOT NULL AND num_nonnulls(friend_id,listing_id)=1
           AND num_nonnulls(policy_epoch,trial_epoch,offer_until)=3));
ALTER TABLE personal_trial_quotes ALTER COLUMN invite_id DROP NOT NULL,
    ADD COLUMN listing_id uuid REFERENCES personal_listings,
    ADD CHECK(num_nonnulls(invite_id,listing_id)=1);
ALTER TABLE personal_trial_holds ALTER COLUMN invite_id DROP NOT NULL,
    ADD COLUMN listing_id uuid REFERENCES personal_listings,
    ADD CHECK(num_nonnulls(invite_id,listing_id)=1);

CREATE FUNCTION personal_public_candidate(buyer_id text,target text) RETURNS boolean LANGUAGE sql VOLATILE AS $$
    SELECT EXISTS(SELECT FROM personal_listings l WHERE l.node_id=target AND l.stopped IS NULL
      AND personal_listing_live(l.listing_id,buyer_id,target) AND l.used_jobs<l.max_jobs
      AND l.spent+l.held<l.max_credits AND NOT EXISTS(SELECT FROM personal_invites i
         WHERE i.buyer=buyer_id AND i.listing_id=l.listing_id AND i.revoked_at IS NOT NULL))
$$;

-- Held quota is already counted by the time dispatch runs. Recheck identity,
-- immutable versions, price and local readiness, not the remaining quota.
CREATE FUNCTION personal_selection_live(r personal_text_reviews,buyer_id text,target text)
RETURNS boolean LANGUAGE sql VOLATILE AS $$
    SELECT EXISTS(SELECT FROM personal_trial t
       JOIN nodes n ON n.node_id=target AND n.state='online' AND n.environment='dev'
       JOIN quote_execution_plans p ON p.target_node_id=n.node_id AND p.quote_id=r.quote_id
         AND p.placement_region=n.region_id
       JOIN quote_metering m ON m.quote_id=r.quote_id AND m.owner_id=buyer_id AND m.provider_owner_id=n.owner_id
       JOIN text_prices v ON v.price_version=m.price_version AND v.enabled AND v.node_id=n.node_id
         AND v.execution_profile_id=p.execution_profile_id AND v.meter_profile_digest=m.meter_profile_digest
       LEFT JOIN personal_supply_policy s ON s.node_id=target
       WHERE NOT t.paused AND r.trial_epoch=t.epoch AND coalesce(s.mode,'enabled')='enabled'
         AND coalesce(s.revision,0)+1=r.policy_epoch AND personal_gate_allows(target,clock_timestamp())
         AND provider_rate_allows(v.node_id,v.execution_profile_id,'text',v.input_price,v.output_price,v.fee_bps)
         AND public.orange_inference_candidate(buyer_id,target)
         AND ( (r.friend_id IS NOT NULL AND personal_invitation_live(r.friend_id,buyer_id,target)
                AND EXISTS(SELECT FROM personal_invites i WHERE i.invite_id=r.friend_id AND i.listing_id IS NULL))
            OR (r.listing_id IS NOT NULL AND personal_listing_live(r.listing_id,buyer_id,target)
                AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.listing_id=r.listing_id
                               AND i.buyer=buyer_id AND i.revoked_at IS NOT NULL))))
$$;

DROP TRIGGER personal_match_before_pin ON personal_text_reviews;
DROP TRIGGER personal_trial_review ON personal_text_reviews;
CREATE TRIGGER personal_match_before_pin AFTER INSERT ON personal_text_reviews
    FOR EACH ROW WHEN (NEW.offer_id IS NULL) EXECUTE FUNCTION match_personal_listing();
CREATE TRIGGER personal_trial_review AFTER INSERT ON personal_text_reviews
    FOR EACH ROW WHEN (NEW.offer_id IS NULL) EXECUTE FUNCTION pin_personal_trial_review();

CREATE FUNCTION pin_personal_selection() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE q record;
BEGIN
    SELECT a.owner_id,p.target_node_id,a.max_amount INTO STRICT q
        FROM quotes a JOIN quote_execution_plans p USING(quote_id) WHERE a.quote_id=NEW.quote_id;
    PERFORM 1 FROM personal_trial FOR SHARE;
    IF NEW.friend_id IS NOT NULL THEN
        PERFORM 1 FROM personal_invites WHERE invite_id=NEW.friend_id AND listing_id IS NULL
            AND used_jobs<max_jobs AND max_credits-spent-held>=q.max_amount FOR SHARE;
    ELSE
        PERFORM 1 FROM personal_listings WHERE listing_id=NEW.listing_id
            AND used_jobs<max_jobs AND max_credits-spent-held>=q.max_amount FOR SHARE;
    END IF;
    IF NOT FOUND OR NEW.offer_until<=extract(epoch FROM clock_timestamp())
       OR NOT personal_selection_live(NEW,q.owner_id,q.target_node_id) THEN
        RAISE EXCEPTION 'selected terms expired' USING ERRCODE='OP501';
    END IF;
    INSERT INTO personal_trial_quotes(quote_id,invite_id,listing_id)
        VALUES(NEW.quote_id,NEW.friend_id,NEW.listing_id);
    RETURN NEW;
END $$;
CREATE TRIGGER personal_selected_review AFTER INSERT ON personal_text_reviews
    FOR EACH ROW WHEN (NEW.offer_id IS NOT NULL) EXECUTE FUNCTION pin_personal_selection();

-- One reviewed CPU slot per physical node across both channels, through
-- settlement. Unresolved Worker attempts independently fence reuse.
CREATE TABLE personal_selected_slots(
    node_id text PRIMARY KEY REFERENCES nodes,
    job_id text UNIQUE NOT NULL REFERENCES jobs
);
CREATE OR REPLACE FUNCTION book_personal_trial() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE matched uuid; r personal_text_reviews%ROWTYPE; target text; mixed boolean;
BEGIN
    SELECT sandbox_funds INTO mixed FROM personal_trial FOR SHARE;
    IF NOT FOUND THEN RETURN NEW; END IF;
    SELECT * INTO r FROM personal_text_reviews WHERE quote_id=NEW.quote_id;
    IF NEW.submitting_user_id IS NULL OR NEW.reserved<=0
       OR NEW.held_gift+NEW.held_earned+NEW.held_purchased<>NEW.reserved
       OR ((NOT mixed OR r.offer_id IS NULL) AND (NEW.held_earned<>0 OR NEW.held_purchased<>0)) THEN
        RAISE EXCEPTION 'trial funding denied' USING ERRCODE='OP501';
    END IF;
    SELECT target_node_id INTO target FROM quote_execution_plans WHERE quote_id=NEW.quote_id;
    PERFORM 1 FROM nodes WHERE node_id=target FOR UPDATE;
    IF EXISTS(SELECT FROM personal_selected_slots WHERE node_id=target) THEN
        RAISE EXCEPTION 'personal node occupied' USING ERRCODE='OP501';
    END IF;
    IF r.offer_id IS NOT NULL THEN
        PERFORM 1 FROM personal_invites WHERE invite_id=r.friend_id FOR UPDATE;
        PERFORM 1 FROM personal_listings WHERE listing_id=r.listing_id FOR UPDATE;
        IF NOT personal_selection_live(r,NEW.owner_id,target)
           OR NOT EXISTS(SELECT FROM users WHERE user_id=NEW.submitting_user_id AND personal_owner_id=NEW.owner_id)
           OR EXISTS(SELECT FROM worker_execution_attempts WHERE node_id=target AND state IN ('offered','started','unknown'))
           OR EXISTS(SELECT FROM quote_execution_plans p JOIN jobs j USING(quote_id)
                  WHERE p.target_node_id=target AND j.job_id<>NEW.job_id AND j.settlement_state='pending') THEN
           RAISE EXCEPTION 'selection unavailable' USING ERRCODE='OP501';
        END IF;
        INSERT INTO personal_selected_slots VALUES(target,NEW.job_id) ON CONFLICT DO NOTHING;
        IF NOT FOUND THEN RAISE EXCEPTION 'personal node occupied' USING ERRCODE='OP501'; END IF;
        IF r.listing_id IS NOT NULL THEN
            INSERT INTO personal_trial_holds(job_id,quote_id,listing_id,amount)
                VALUES(NEW.job_id,NEW.quote_id,r.listing_id,NEW.reserved);
            RETURN NEW;
        END IF;
    END IF;
    UPDATE personal_invites i SET used_jobs=used_jobs+1,held=held+NEW.reserved
        FROM personal_trial_quotes t,quote_execution_plans p,users u
        WHERE t.quote_id=NEW.quote_id AND t.invite_id=i.invite_id
        AND p.quote_id=NEW.quote_id AND p.target_node_id=i.node_id
        AND u.user_id=NEW.submitting_user_id AND u.personal_owner_id=i.buyer
        AND personal_invitation_live(i.invite_id,NEW.owner_id,p.target_node_id)
        AND i.revoked_at IS NULL AND i.used_jobs<i.max_jobs AND i.max_credits-i.spent-i.held>=NEW.reserved
        RETURNING i.invite_id INTO matched;
    IF matched IS NULL THEN RAISE EXCEPTION 'trial limit or invitation' USING ERRCODE='OP501'; END IF;
    INSERT INTO personal_trial_holds(job_id,quote_id,invite_id,amount) VALUES(NEW.job_id,NEW.quote_id,matched,NEW.reserved);
    RETURN NEW;
END $$;

CREATE FUNCTION release_personal_slot() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM personal_selected_slots WHERE job_id=NEW.job_id;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_release_slot AFTER UPDATE OF settlement_state ON jobs
    FOR EACH ROW WHEN (OLD.settlement_state='pending' AND NEW.settlement_state<>'pending')
    EXECUTE FUNCTION release_personal_slot();

CREATE OR REPLACE FUNCTION personal_trial_dispatch(p_job text,p_node text) RETURNS boolean LANGUAGE sql VOLATILE AS $$
    SELECT NOT EXISTS(SELECT FROM personal_trial) OR EXISTS(
        SELECT FROM personal_trial_holds h JOIN jobs j USING(job_id)
        JOIN personal_text_reviews r ON r.quote_id=h.quote_id
        WHERE h.job_id=p_job AND h.charge IS NULL
        AND CASE WHEN r.offer_id IS NULL THEN personal_invitation_live(h.invite_id,j.owner_id,p_node)
            ELSE EXISTS(SELECT FROM personal_selected_slots WHERE node_id=p_node AND job_id=p_job)
             AND personal_selection_live(r,j.owner_id,p_node) END)
$$;
CREATE OR REPLACE FUNCTION update_personal_listing_quota() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE selected uuid;
BEGIN
    selected:=coalesce(NEW.listing_id,(SELECT listing_id FROM personal_invites WHERE invite_id=NEW.invite_id));
    IF selected IS NULL THEN RETURN NEW; END IF;
    IF TG_OP='INSERT' THEN
        UPDATE personal_listings SET held=held+NEW.amount,used_jobs=used_jobs+1
         WHERE listing_id=selected AND stopped IS NULL AND ends>clock_timestamp()
          AND used_jobs<max_jobs AND max_credits-held-spent>=NEW.amount;
        IF NOT FOUND THEN RAISE EXCEPTION 'listing exhausted' USING ERRCODE='OP501'; END IF;
    ELSIF OLD.charge IS NULL AND NEW.charge IS NOT NULL THEN
        UPDATE personal_listings SET held=held-NEW.amount,spent=spent+NEW.charge WHERE listing_id=selected;
    END IF;
    RETURN NEW;
END $$;
CREATE OR REPLACE FUNCTION fence_personal_listing() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE listing uuid;
BEGIN
    IF TG_OP='INSERT' OR (NEW.state='started' AND OLD.state='offered') THEN
        SELECT coalesce(h.listing_id,i.listing_id) INTO listing FROM personal_trial_holds h LEFT JOIN personal_invites i USING(invite_id)
            WHERE h.job_id=NEW.job_id;
        IF listing IS NOT NULL THEN
            PERFORM 1 FROM personal_listings WHERE listing_id=listing AND stopped IS NULL AND ends>clock_timestamp() FOR SHARE;
            IF NOT FOUND THEN RAISE EXCEPTION 'listing withdrawn' USING ERRCODE='OP501'; END IF;
        END IF;
    END IF;
    RETURN NEW;
END $$;

-- Verify the original three-bucket split, including zero entries, for every
-- settlement. Public supply is attributed directly to its immutable listing.
CREATE OR REPLACE VIEW personal_trial_receipts AS
 SELECT j.job_id,j.owner_id AS buyer,j.submitting_user_id AS requester,i.provider,
        u.input_units,u.output_units,m.input_price,m.output_price,j.reserved,s.charge,
        s.platform_fee,s.provider_pending,q.price_version,
        CASE WHEN r.offer_id IS NULL THEN i.node_id ELSE 'offer.'||r.offer_id END AS node_id,
        (u.input_units=m.input_units AND NOT u.has_tools AND u.output_units<=m.output_limit
         AND s.charge=j.charge AND j.charge=h.charge AND s.charge<=j.reserved AND h.amount=j.reserved
         AND m.provider_owner_id=s.provider_owner_id AND s.provider_owner_id=i.provider
         AND s.platform_fee=div(s.charge::numeric*m.fee_bps,10000)
         AND s.charge=div(u.input_units::numeric*m.input_price+999,1000)+div(u.output_units::numeric*m.output_price+999,1000)
         AND s.provider_pending+s.platform_fee=s.charge AND c.response_digest=u.response_digest
         AND t.business_key='settle:'||j.job_id AND t.owner_id=j.owner_id
         AND j.reserved=j.held_gift+j.held_earned+j.held_purchased
         AND (SELECT count(*)=8 AND sum(e.amount::numeric)=0 AND bool_and(
                e.amount IS NOT DISTINCT FROM CASE e.account
                  WHEN j.owner_id||':gift:reserved' THEN -j.held_gift
                  WHEN j.owner_id||':gift:available' THEN greatest(j.held_gift-s.charge,0)
                  WHEN j.owner_id||':earned:reserved' THEN -j.held_earned
                  WHEN j.owner_id||':earned:available' THEN greatest(j.held_earned-greatest(s.charge-j.held_gift,0),0)
                  WHEN j.owner_id||':purchased:reserved' THEN -j.held_purchased
                  WHEN j.owner_id||':purchased:available' THEN j.held_purchased-greatest(s.charge-j.held_gift-j.held_earned,0)
                  WHEN i.provider||':earned:pending' THEN s.provider_pending
                  WHEN 'platform:fees' THEN s.platform_fee END)
              FROM ledger_entries e WHERE e.transaction_id=s.transaction_id)) IS TRUE AS verified
 FROM jobs j JOIN personal_text_approvals a ON a.job_id=j.job_id AND a.quote_id=j.quote_id
 JOIN personal_trial_holds h ON h.job_id=j.job_id AND h.quote_id=j.quote_id
 JOIN personal_text_reviews r ON r.quote_id=j.quote_id
 JOIN LATERAL (
   SELECT g.provider,g.node_id FROM personal_invites g WHERE g.invite_id=h.invite_id AND g.buyer=j.owner_id
   UNION ALL
   SELECT l.provider,l.node_id FROM personal_listings l WHERE l.listing_id=h.listing_id
 ) i ON true
 JOIN quotes q ON q.quote_id=j.quote_id JOIN quote_execution_plans p ON p.quote_id=q.quote_id AND p.target_node_id=i.node_id
 JOIN nodes n ON n.node_id=i.node_id AND n.environment='dev'
 JOIN quote_metering m ON m.quote_id=q.quote_id AND m.owner_id=j.owner_id AND m.requester_id=j.submitting_user_id
 JOIN job_usage_facts u ON u.job_id=j.job_id JOIN job_settlements s ON s.job_id=j.job_id
 JOIN job_response_commits c ON c.job_id=j.job_id JOIN ledger_transactions t ON t.transaction_id=s.transaction_id
 WHERE j.settlement_state='settled';
