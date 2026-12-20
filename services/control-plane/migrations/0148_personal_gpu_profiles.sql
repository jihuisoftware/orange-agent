-- Personal pilot only. Enrolling a node, declaring a GPU, and reviewing
-- the executable/model/meter combination are distinct decisions.
CREATE TABLE personal_gpu_boards(
    node_id text PRIMARY KEY REFERENCES nodes,
    owner_id text NOT NULL REFERENCES owners,
    board text UNIQUE NOT NULL CHECK(board ~ '^GPU-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$')
);
CREATE TRIGGER immutable_personal_board BEFORE UPDATE OR DELETE ON personal_gpu_boards
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

CREATE TABLE reviewed_gpu_profiles(
    execution_profile_id text PRIMARY KEY REFERENCES reviewed_execution_profiles,
    node_id text NOT NULL REFERENCES personal_gpu_boards,
    profile jsonb NOT NULL CHECK(jsonb_typeof(profile)='object'),
    meter_profile_digest text NOT NULL REFERENCES trusted_meter_profiles,
    capabilities_digest text NOT NULL CHECK(capabilities_digest ~ '^[0-9a-f]{64}$'),
    context_tokens int NOT NULL CHECK(context_tokens BETWEEN 512 AND 32768)
);
CREATE FUNCTION check_personal_gpu_profile() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    PERFORM 1 FROM personal_gpu_boards b
        JOIN nodes n USING(node_id)
        JOIN users u ON u.personal_owner_id=b.owner_id
        JOIN reviewed_execution_profiles r ON r.execution_profile_id=NEW.execution_profile_id
        JOIN trusted_meter_profiles m ON m.profile_digest=NEW.meter_profile_digest
        WHERE b.node_id=NEW.node_id AND n.environment='dev' AND b.owner_id=n.owner_id AND u.active
          AND NEW.profile->'policy'->>'uuid'=b.board
          AND NEW.profile->>'model_sha256'=r.model_sha256 AND m.descriptor->>'model_sha256'=r.model_sha256
          AND NEW.profile->>'model_version'=r.model_version_id AND m.descriptor->>'model_version'=r.model_version_id
          AND NEW.profile->>'context_tokens'=NEW.context_tokens::text
          AND m.descriptor->>'context_tokens'=NEW.context_tokens::text
          AND r.execution_profile_digest<>m.descriptor->>'execution_digest'
          AND NOT EXISTS(SELECT FROM reviewed_cpu_profiles WHERE execution_profile_id=NEW.execution_profile_id)
          FOR SHARE OF b,n,r,m;
    IF NOT FOUND THEN RAISE EXCEPTION 'unreviewed GPU or meter mismatch' USING ERRCODE='OP501'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_gpu_profile_gate BEFORE INSERT ON reviewed_gpu_profiles
    FOR EACH ROW EXECUTE FUNCTION check_personal_gpu_profile();
CREATE TRIGGER immutable_gpu_profile BEFORE UPDATE OR DELETE ON reviewed_gpu_profiles
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

-- The canonical input/output meter stays server-side. An alternate execution
-- digest is allowed only for the exact explicitly reviewed GPU/meter pair.
CREATE FUNCTION personal_gpu_live(target text,profile_id text,meter text)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS(SELECT FROM reviewed_gpu_profiles g
        JOIN personal_gpu_boards b USING(node_id)
        JOIN nodes n ON n.node_id=b.node_id AND n.owner_id=b.owner_id AND n.environment='dev'
        JOIN users u ON u.personal_owner_id=b.owner_id AND u.active
        JOIN worker_sessions s ON s.node_id=g.node_id AND s.capabilities_digest=g.capabilities_digest
        JOIN worker_credentials c ON c.node_id=s.node_id AND c.certificate_sha256=s.certificate_sha256
        CROSS JOIN personal_trial t
        WHERE g.node_id=target AND g.execution_profile_id=profile_id AND g.meter_profile_digest=meter
            AND c.enrollment_user_id=u.user_id AND s.cpu_cleanup_version=1 AND s.output_version=1
            AND s.expires_at>statement_timestamp() AND NOT t.paused AND t.ends_at>statement_timestamp())
$$;

CREATE FUNCTION require_selected_gpu() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF EXISTS(SELECT FROM quote_execution_plans p JOIN reviewed_gpu_profiles g USING(execution_profile_id)
              WHERE p.quote_id=NEW.quote_id)
       AND NOT EXISTS(SELECT FROM quote_execution_plans p JOIN quote_metering m USING(quote_id)
         JOIN personal_text_reviews r USING(quote_id)
         JOIN personal_selected_slots s ON s.node_id=p.target_node_id AND s.job_id=NEW.job_id
         WHERE p.quote_id=NEW.quote_id AND r.offer_id IS NOT NULL
           AND personal_gpu_live(p.target_node_id,p.execution_profile_id,m.meter_profile_digest)) THEN
        RAISE EXCEPTION 'GPU requires selected personal origin' USING ERRCODE='OP501';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER require_selected_gpu_hold BEFORE INSERT ON personal_trial_holds
    FOR EACH ROW EXECUTE FUNCTION require_selected_gpu();

-- Keep a single receipt uniqueness boundary and foreign keys. The legacy
-- read projection has CPU rows only. GPU reports have a separate RPC.
ALTER TABLE worker_cpu_cleanup_receipts RENAME TO worker_model_cleanup_receipts;
CREATE VIEW worker_cpu_cleanup_receipts AS SELECT * FROM worker_model_cleanup_receipts
    WHERE evidence->'process'->>'cpu_only'='true' WITH LOCAL CHECK OPTION;
CREATE VIEW worker_gpu_cleanup_receipts AS SELECT * FROM worker_model_cleanup_receipts
    WHERE evidence->'process'->>'cpu_only'='false' WITH LOCAL CHECK OPTION;
CREATE OR REPLACE FUNCTION public.guard_interrupted_attempt() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF EXISTS(SELECT FROM public.personal_supply_changes WHERE interrupt_attempt=OLD.attempt_id)
       AND NOT (NEW.state='closed' AND EXISTS(
           SELECT FROM public.worker_model_cleanup_receipts
           WHERE attempt_id=OLD.attempt_id AND node_id=OLD.node_id AND job_id=OLD.job_id)) THEN
        RAISE EXCEPTION 'interrupted attempt requires cleanup' USING ERRCODE='OA128';
    END IF;
    RETURN NEW;
END $$;

-- A running worker reports busy. That is never fresh capacity, but it
-- permits renewal of the exact started assignment on its original session.
CREATE OR REPLACE FUNCTION personal_selection_live(r personal_text_reviews,buyer_id text,target text)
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
         AND coalesce(s.revision,0)+1=r.policy_epoch AND (personal_gate_allows(target,clock_timestamp())
             OR EXISTS(SELECT FROM personal_gate(target,clock_timestamp()) gate
                 CROSS JOIN personal_selected_slots sl
                 JOIN jobs j USING(job_id)
                 JOIN worker_execution_attempts w ON w.job_id=sl.job_id AND w.node_id=sl.node_id
                 JOIN worker_sessions live ON live.node_id=w.node_id AND live.session_id=w.session_id
                    AND live.connection_epoch=w.connection_epoch
                 WHERE gate.window_open AND gate.local_state='busy' AND sl.node_id=target
                    AND j.quote_id=r.quote_id AND w.state='started'))
         AND provider_rate_allows(v.node_id,v.execution_profile_id,'text',v.input_price,v.output_price,v.fee_bps)
         AND public.orange_inference_candidate(buyer_id,target)
         AND ( (r.friend_id IS NOT NULL AND personal_invitation_live(r.friend_id,buyer_id,target)
                AND EXISTS(SELECT FROM personal_invites i WHERE i.invite_id=r.friend_id AND i.listing_id IS NULL))
            OR (r.listing_id IS NOT NULL AND personal_listing_live(r.listing_id,buyer_id,target)
                AND NOT EXISTS(SELECT FROM personal_invites i WHERE i.listing_id=r.listing_id
                               AND i.buyer=buyer_id AND i.revoked_at IS NOT NULL))))
$$;
