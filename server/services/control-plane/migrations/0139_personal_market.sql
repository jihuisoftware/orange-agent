-- Local matching on a trial database. Listing a node never opens a network
-- listener or changes its contribution settings, price or execution profile.
CREATE TABLE personal_listings (
    listing_id uuid PRIMARY KEY,
    node_id text NOT NULL REFERENCES nodes(node_id),
    provider text NOT NULL REFERENCES users(personal_owner_id),
    begins timestamptz NOT NULL DEFAULT clock_timestamp(),
    ends timestamptz NOT NULL CHECK(ends>begins),
    stopped timestamptz,
    max_jobs integer NOT NULL CHECK(max_jobs BETWEEN 1 AND 100000),
    max_credits bigint NOT NULL CHECK(max_credits BETWEEN 1 AND 1000000000000),
    used_jobs integer NOT NULL DEFAULT 0 CHECK(used_jobs BETWEEN 0 AND max_jobs),
    held bigint NOT NULL DEFAULT 0 CHECK(held>=0),
    spent bigint NOT NULL DEFAULT 0 CHECK(spent>=0),
    CHECK(held+spent<=max_credits)
);
CREATE UNIQUE INDEX personal_current_listing ON personal_listings(node_id) WHERE stopped IS NULL;
ALTER TABLE personal_invites ADD COLUMN listing_id uuid REFERENCES personal_listings;
CREATE FUNCTION guard_local_listing() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='DELETE' OR (TG_OP='UPDATE' AND (
        (to_jsonb(NEW)-ARRAY['stopped','used_jobs','held','spent']) IS DISTINCT FROM
        (to_jsonb(OLD)-ARRAY['stopped','used_jobs','held','spent'])
        OR (OLD.stopped IS NOT NULL AND OLD.stopped IS DISTINCT FROM NEW.stopped)
        OR NEW.used_jobs<OLD.used_jobs OR NEW.spent<OLD.spent)) THEN
        RAISE EXCEPTION 'immutable listing terms' USING ERRCODE='23514';
    END IF;
    IF TG_OP='INSERT' AND NOT EXISTS(
        SELECT FROM personal_trial t JOIN nodes n ON n.node_id=NEW.node_id
        WHERE n.owner_id=NEW.provider AND n.environment='dev' AND NOT t.paused
        AND NEW.begins>=t.started_at AND NEW.ends<=t.ends_at AND NEW.stopped IS NULL
        AND NEW.held=0 AND NEW.spent=0 AND NEW.used_jobs=0
    ) THEN RAISE EXCEPTION 'invalid local listing' USING ERRCODE='23514'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_listing_guard BEFORE INSERT OR UPDATE OR DELETE ON personal_listings
    FOR EACH ROW EXECUTE FUNCTION guard_local_listing();

CREATE FUNCTION personal_listing_live(p_listing uuid,p_owner text,p_node text) RETURNS boolean
LANGUAGE sql VOLATILE AS $$
    SELECT EXISTS(SELECT FROM personal_listings l JOIN nodes n USING(node_id)
        CROSS JOIN personal_trial t
        JOIN users a ON a.personal_owner_id=p_owner AND a.active
        JOIN owners u ON u.owner_id=a.personal_owner_id AND u.state='active'
        WHERE l.listing_id=p_listing AND l.node_id=p_node AND n.environment='dev'
        AND n.owner_id=l.provider AND l.provider<>p_owner AND NOT t.paused
        AND EXISTS(SELECT FROM users p JOIN owners o ON o.owner_id=p.personal_owner_id
          WHERE p.personal_owner_id=l.provider AND p.active AND o.state='active')
        AND l.stopped IS NULL AND l.begins<=clock_timestamp() AND clock_timestamp()<least(t.ends_at,l.ends))
$$;

ALTER FUNCTION personal_invitation_live(uuid,text,text) RENAME TO personal_invitation_identity;
CREATE FUNCTION personal_invitation_live(p_id uuid,p_owner text,p_node text) RETURNS boolean
LANGUAGE sql VOLATILE AS $$
    SELECT personal_invitation_identity(p_id,p_owner,p_node)
       AND EXISTS(SELECT FROM personal_invites i WHERE i.invite_id=p_id
          AND (i.listing_id IS NULL OR personal_listing_live(i.listing_id,p_owner,p_node)))
$$;

CREATE OR REPLACE FUNCTION personal_trial_candidate(p_owner text,p_node text) RETURNS boolean
LANGUAGE sql VOLATILE AS $$
    SELECT NOT EXISTS(SELECT FROM personal_trial) OR EXISTS(
        SELECT FROM personal_invites i LEFT JOIN personal_listings l USING(listing_id)
        WHERE i.buyer=p_owner AND i.node_id=p_node AND i.revoked_at IS NULL
        AND i.used_jobs<i.max_jobs AND i.spent+i.held<i.max_credits
        AND (i.listing_id IS NULL OR (l.used_jobs<l.max_jobs AND l.spent+l.held<l.max_credits))
        AND personal_invitation_live(i.invite_id,p_owner,p_node))
      OR (NOT EXISTS(SELECT FROM personal_invites i WHERE i.buyer=p_owner AND i.node_id=p_node AND i.revoked_at IS NULL AND i.listing_id IS NULL)
        AND EXISTS(SELECT FROM personal_listings l WHERE l.node_id=p_node AND l.stopped IS NULL
        AND l.used_jobs<l.max_jobs AND l.spent+l.held<l.max_credits AND personal_listing_live(l.listing_id,p_owner,p_node)
        AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.buyer=p_owner AND i.listing_id=l.listing_id AND i.revoked_at IS NOT NULL)))
$$;

-- Bind a non-invited customer to one live listing at review. Never change a
-- quote's recipient or revive an authorization when a listing is replaced.
CREATE FUNCTION match_personal_listing() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE q record; l personal_listings%ROWTYPE;
BEGIN
    IF NOT EXISTS(SELECT FROM personal_trial) THEN RETURN NEW; END IF;
    SELECT a.owner_id,p.target_node_id,a.max_amount INTO STRICT q
        FROM quotes a JOIN quote_execution_plans p USING(quote_id) WHERE a.quote_id=NEW.quote_id;
    IF EXISTS(SELECT FROM personal_invites WHERE buyer=q.owner_id AND node_id=q.target_node_id
              AND listing_id IS NULL AND revoked_at IS NULL) THEN RETURN NEW; END IF;
    SELECT * INTO l FROM personal_listings WHERE node_id=q.target_node_id AND stopped IS NULL FOR UPDATE;
    IF NOT FOUND OR NOT personal_listing_live(l.listing_id,q.owner_id,q.target_node_id)
       OR l.max_credits-l.spent-l.held<q.max_amount OR l.used_jobs>=l.max_jobs
       OR EXISTS(SELECT FROM personal_invites WHERE listing_id=l.listing_id AND buyer=q.owner_id AND revoked_at IS NOT NULL)
    THEN RAISE EXCEPTION 'listing not eligible' USING ERRCODE='OP501'; END IF;
    UPDATE personal_invites SET revoked_at=clock_timestamp() WHERE buyer=q.owner_id AND node_id=l.node_id
        AND listing_id<>l.listing_id AND revoked_at IS NULL;
    INSERT INTO personal_invites(invite_id,buyer,provider,node_id,not_before,expires_at,max_jobs,max_credits,listing_id)
        VALUES(gen_random_uuid(),q.owner_id,l.provider,l.node_id,l.begins,l.ends,l.max_jobs,l.max_credits,l.listing_id)
        ON CONFLICT(buyer,node_id) WHERE revoked_at IS NULL DO NOTHING;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_match_before_pin AFTER INSERT ON personal_text_reviews
    FOR EACH ROW EXECUTE FUNCTION match_personal_listing();

CREATE FUNCTION update_personal_listing_quota() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE selected uuid;
BEGIN
    SELECT listing_id INTO selected FROM personal_invites WHERE invite_id=NEW.invite_id;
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
CREATE TRIGGER personal_market_quota AFTER INSERT OR UPDATE OF charge ON personal_trial_holds
    FOR EACH ROW EXECUTE FUNCTION update_personal_listing_quota();

CREATE TABLE personal_delivery_reviews (
    job_id text PRIMARY KEY REFERENCES personal_trial_holds,
    requester text NOT NULL REFERENCES users(user_id),
    ticket uuid UNIQUE NOT NULL,
    category text NOT NULL CHECK(category IN ('charge','delivery','quality')),
    evidence jsonb NOT NULL,
    disposition text NOT NULL CHECK(disposition IN ('verified','needs_review')),
    opened_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER personal_review_immutable BEFORE UPDATE OR DELETE ON personal_delivery_reviews
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE TABLE personal_review_closures (
    job_id text PRIMARY KEY REFERENCES personal_delivery_reviews,
    requester text NOT NULL REFERENCES users(user_id),
    action text NOT NULL CHECK(action IN ('accepted','withdrawn')),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE TRIGGER personal_review_closure_immutable BEFORE UPDATE OR DELETE ON personal_review_closures
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

-- Serialize a listing withdrawal with the final offer and start checks as
-- well as with the quota update. Cleanup and settlement always remain possible.
CREATE FUNCTION fence_personal_listing() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE listing uuid;
BEGIN
    IF TG_OP='INSERT' OR (NEW.state='started' AND OLD.state='offered') THEN
        SELECT i.listing_id INTO listing FROM personal_trial_holds h JOIN personal_invites i USING(invite_id)
            WHERE h.job_id=NEW.job_id;
        IF listing IS NOT NULL THEN
            PERFORM 1 FROM personal_listings WHERE listing_id=listing AND stopped IS NULL AND ends>clock_timestamp() FOR SHARE;
            IF NOT FOUND THEN RAISE EXCEPTION 'listing withdrawn' USING ERRCODE='OP501'; END IF;
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_listing_fence BEFORE INSERT OR UPDATE OF state ON worker_execution_attempts
    FOR EACH ROW EXECUTE FUNCTION fence_personal_listing();
