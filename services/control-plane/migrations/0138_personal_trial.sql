-- A trial is explicitly enabled on its own development database. Old databases
-- retain their existing semantics until the operator opts in. Once enabled,
-- suspension or expiry never restores the legacy admission path.
CREATE TABLE personal_trial (
    singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
    started_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    ends_at timestamptz NOT NULL,
    paused boolean NOT NULL DEFAULT false,
    CHECK(ends_at > started_at AND ends_at <= started_at+interval '90 days')
);
CREATE TRIGGER personal_trial_no_delete BEFORE DELETE ON personal_trial
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

CREATE TABLE personal_invites (
    invite_id uuid PRIMARY KEY,
    buyer text NOT NULL REFERENCES users(personal_owner_id),
    provider text NOT NULL REFERENCES users(personal_owner_id),
    node_id text NOT NULL REFERENCES nodes(node_id),
    not_before timestamptz NOT NULL,
    expires_at timestamptz NOT NULL,
    revoked_at timestamptz,
    max_jobs integer NOT NULL CHECK(max_jobs BETWEEN 1 AND 100000),
    max_credits bigint NOT NULL CHECK(max_credits BETWEEN 1 AND 1000000000000),
    used_jobs integer NOT NULL DEFAULT 0 CHECK(used_jobs BETWEEN 0 AND max_jobs),
    held bigint NOT NULL DEFAULT 0 CHECK(held>=0),
    spent bigint NOT NULL DEFAULT 0 CHECK(spent>=0),
    CHECK(held+spent<=max_credits),
    CHECK(buyer<>provider AND expires_at>not_before)
);
CREATE UNIQUE INDEX personal_one_invite ON personal_invites(buyer,node_id) WHERE revoked_at IS NULL;
CREATE TABLE personal_trial_quotes(
    quote_id text PRIMARY KEY REFERENCES quotes,
    invite_id uuid NOT NULL REFERENCES personal_invites
);
CREATE TABLE personal_trial_holds (
    job_id text PRIMARY KEY REFERENCES jobs,
    quote_id text UNIQUE NOT NULL REFERENCES personal_trial_quotes,
    invite_id uuid NOT NULL REFERENCES personal_invites,
    amount bigint NOT NULL CHECK(amount>=0),
    charge bigint CHECK(charge BETWEEN 0 AND amount)
);
CREATE TRIGGER personal_trial_quote_immutable BEFORE UPDATE OR DELETE ON personal_trial_quotes
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

CREATE FUNCTION guard_personal_invitation() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='DELETE' OR (TG_OP='UPDATE' AND (
       (to_jsonb(OLD)-ARRAY['revoked_at','used_jobs','held','spent']) IS DISTINCT FROM
       (to_jsonb(NEW)-ARRAY['revoked_at','used_jobs','held','spent'])
       OR (OLD.revoked_at IS NOT NULL AND OLD.revoked_at IS DISTINCT FROM NEW.revoked_at)
       OR NEW.used_jobs<OLD.used_jobs OR NEW.spent<OLD.spent)) THEN
        RAISE EXCEPTION 'immutable invitation terms' USING ERRCODE='23514';
    END IF;
    IF TG_OP='INSERT' AND NOT EXISTS(
        SELECT FROM personal_trial t JOIN nodes n ON n.node_id=NEW.node_id
        WHERE n.environment='dev' AND n.owner_id=NEW.provider
        AND NEW.not_before>=t.started_at AND NEW.expires_at<=t.ends_at
        AND NEW.used_jobs=0 AND NEW.held=0 AND NEW.spent=0 AND NEW.revoked_at IS NULL
    ) THEN RAISE EXCEPTION 'invalid trial invitation' USING ERRCODE='23514'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_invitation_terms BEFORE INSERT OR UPDATE OR DELETE ON personal_invites
    FOR EACH ROW EXECUTE FUNCTION guard_personal_invitation();

CREATE FUNCTION personal_invitation_live(p_id uuid,p_owner text,p_node text) RETURNS boolean
LANGUAGE sql VOLATILE AS $$
    SELECT EXISTS(
        SELECT FROM personal_trial t JOIN personal_invites i ON i.invite_id=p_id
        JOIN nodes n ON n.node_id=i.node_id AND n.owner_id=i.provider AND n.environment='dev'
        JOIN users a ON a.personal_owner_id=i.buyer AND a.active
        JOIN users b ON b.personal_owner_id=i.provider AND b.active
        JOIN owners o ON o.owner_id=i.provider AND o.state='active'
        JOIN owners u ON u.owner_id=i.buyer AND u.state='active'
        WHERE i.buyer=p_owner AND i.node_id=p_node AND NOT t.paused AND i.revoked_at IS NULL
        AND clock_timestamp()>=i.not_before AND clock_timestamp()<least(i.expires_at,t.ends_at)
    )
$$;
CREATE FUNCTION personal_trial_candidate(p_owner text,p_node text) RETURNS boolean
LANGUAGE sql VOLATILE AS $$
    SELECT NOT EXISTS(SELECT FROM personal_trial) OR EXISTS(
        SELECT FROM personal_invites i WHERE i.buyer=p_owner AND i.node_id=p_node
         AND i.revoked_at IS NULL AND i.used_jobs<i.max_jobs AND i.spent+i.held<i.max_credits
         AND personal_invitation_live(i.invite_id,p_owner,p_node))
$$;

CREATE FUNCTION pin_personal_trial_review() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE matched uuid;
BEGIN
    IF NOT EXISTS(SELECT FROM personal_trial) THEN RETURN NEW; END IF;
    SELECT i.invite_id INTO matched FROM quotes q JOIN quote_execution_plans p USING(quote_id)
        JOIN personal_invites i ON i.buyer=q.owner_id AND i.node_id=p.target_node_id AND i.revoked_at IS NULL
        JOIN quote_metering m ON m.quote_id=q.quote_id AND m.provider_owner_id=i.provider
        WHERE q.quote_id=NEW.quote_id AND i.used_jobs<i.max_jobs AND i.spent+i.held+q.max_amount<=i.max_credits
        AND personal_invitation_live(i.invite_id,q.owner_id,p.target_node_id) FOR SHARE OF i;
    IF matched IS NULL THEN RAISE EXCEPTION 'trial permission denied' USING ERRCODE='OP501'; END IF;
    INSERT INTO personal_trial_quotes VALUES(NEW.quote_id,matched);
    RETURN NEW;
END $$;
CREATE TRIGGER personal_trial_review AFTER INSERT ON personal_text_reviews
    FOR EACH ROW EXECUTE FUNCTION pin_personal_trial_review();

-- Same transaction as the original reservation. Never add a second wallet
-- or a parallel settlement entry. The trial cap is only a local spending guard.
CREATE FUNCTION book_personal_trial() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE matched uuid;
BEGIN
    IF NOT EXISTS(SELECT FROM personal_trial) THEN RETURN NEW; END IF;
    PERFORM 1 FROM personal_trial FOR SHARE;
    IF NEW.held_purchased<>0 OR NEW.held_earned<>0 OR NEW.held_gift<>NEW.reserved
       OR NEW.submitting_user_id IS NULL OR NEW.reserved<=0 THEN
        RAISE EXCEPTION 'trial requires test grant' USING ERRCODE='OP501';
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
CREATE TRIGGER personal_trial_booking AFTER INSERT ON jobs
    FOR EACH ROW EXECUTE FUNCTION book_personal_trial();

CREATE FUNCTION require_personal_trial_approval() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS(SELECT FROM personal_trial_holds WHERE job_id=NEW.job_id) AND
       NOT EXISTS(SELECT FROM personal_text_approvals WHERE job_id=NEW.job_id AND quote_id=NEW.quote_id) THEN
        RAISE EXCEPTION 'missing personal approval' USING ERRCODE='OP501';
    END IF;
    RETURN NEW;
END $$;
CREATE CONSTRAINT TRIGGER personal_trial_exact_approval AFTER INSERT ON jobs
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION require_personal_trial_approval();

CREATE FUNCTION settle_personal_trial_cap() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE h personal_trial_holds%ROWTYPE;
BEGIN
    IF OLD.settlement_state='pending' AND NEW.settlement_state<>'pending' THEN
        UPDATE personal_trial_holds SET charge=CASE WHEN NEW.settlement_state='reversed' THEN 0 ELSE NEW.charge END
        WHERE job_id=NEW.job_id AND charge IS NULL RETURNING * INTO h;
        IF FOUND THEN
            IF h.charge IS NULL THEN RAISE EXCEPTION 'unverified charge' USING ERRCODE='OP501'; END IF;
            UPDATE personal_invites SET held=held-h.amount,spent=spent+h.charge WHERE invite_id=h.invite_id;
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_trial_settlement AFTER UPDATE OF settlement_state ON jobs
    FOR EACH ROW EXECUTE FUNCTION settle_personal_trial_cap();

CREATE FUNCTION personal_trial_dispatch(p_job text,p_node text) RETURNS boolean LANGUAGE sql VOLATILE AS $$
    SELECT NOT EXISTS(SELECT FROM personal_trial) OR EXISTS(
        SELECT FROM personal_trial_holds h JOIN jobs j USING(job_id)
        WHERE h.job_id=p_job AND h.charge IS NULL AND personal_invitation_live(h.invite_id,j.owner_id,p_node))
$$;
CREATE FUNCTION guard_personal_trial_execution() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NOT EXISTS(SELECT FROM personal_trial) THEN RETURN NEW; END IF;
    IF TG_OP='INSERT' OR (NEW.state='started' AND OLD.state='offered') THEN
        PERFORM 1 FROM personal_trial FOR SHARE;
        PERFORM 1 FROM personal_invites i JOIN personal_trial_holds h USING(invite_id)
            WHERE h.job_id=NEW.job_id FOR SHARE OF i;
        IF NOT personal_trial_dispatch(NEW.job_id,NEW.node_id) THEN
            RAISE EXCEPTION 'trial dispatch denied' USING ERRCODE='OP501';
        END IF;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_trial_execution BEFORE INSERT OR UPDATE OF state ON worker_execution_attempts
    FOR EACH ROW EXECUTE FUNCTION guard_personal_trial_execution();
