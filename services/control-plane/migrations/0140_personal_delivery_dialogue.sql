-- Dedicated, non-monetary personal trial delivery reviews.
ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review'));

ALTER TABLE personal_review_closures DROP CONSTRAINT personal_review_closures_action_check,
    ADD CHECK(action IN ('accepted','withdrawn','resolved'));

-- Both positions are append-only. No monetary authority is delegated.
CREATE TABLE personal_review_positions(
    job_id text NOT NULL REFERENCES personal_delivery_reviews,
    party text NOT NULL CHECK(party IN ('supplier','requester')),
    author text NOT NULL REFERENCES users(user_id),
    position text NOT NULL,
    basis text NOT NULL CHECK(basis ~ '^[0-9a-f]{64}$'),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY(job_id,party),
    CHECK ((party='supplier' AND position IN ('stand_by_delivery','acknowledge_issue')) OR
           (party='requester' AND position IN ('agree','contest')))
);
CREATE TRIGGER personal_review_position_immutable BEFORE UPDATE OR DELETE ON personal_review_positions
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();

-- Check the original gift-only ledger entry-by-entry, including the released
-- remainder. No mutable wallet balance or later price is used to infer a charge.
CREATE VIEW personal_trial_receipts AS
 SELECT j.job_id,j.owner_id AS buyer,j.submitting_user_id AS requester,i.provider,
        u.input_units,u.output_units,m.input_price,m.output_price,j.reserved,s.charge,
        s.platform_fee,s.provider_pending,q.price_version,i.node_id,
        (u.input_units=m.input_units AND NOT u.has_tools AND u.output_units<=m.output_limit
         AND s.charge=j.charge AND j.charge=h.charge AND s.charge<=j.reserved AND h.amount=j.reserved
         AND m.provider_owner_id=s.provider_owner_id AND s.provider_owner_id=i.provider
         AND s.platform_fee=div(s.charge::numeric*m.fee_bps,10000)
         AND s.charge=div(u.input_units::numeric*m.input_price+999,1000)+div(u.output_units::numeric*m.output_price+999,1000)
         AND s.provider_pending+s.platform_fee=s.charge AND c.response_digest=u.response_digest
         AND t.business_key='settle:'||j.job_id AND t.owner_id=j.owner_id
         AND (SELECT count(*)=8 AND sum(e.amount::numeric)=0 AND bool_and(
                e.amount IS NOT DISTINCT FROM CASE e.account
                  WHEN j.owner_id||':gift:reserved' THEN -j.reserved
                  WHEN j.owner_id||':gift:available' THEN j.reserved-s.charge
                  WHEN j.owner_id||':earned:reserved' THEN 0
                  WHEN j.owner_id||':earned:available' THEN 0
                  WHEN j.owner_id||':purchased:reserved' THEN 0
                  WHEN j.owner_id||':purchased:available' THEN 0
                  WHEN i.provider||':earned:pending' THEN s.provider_pending
                  WHEN 'platform:fees' THEN s.platform_fee END)
              FROM ledger_entries e WHERE e.transaction_id=s.transaction_id)) IS TRUE AS verified
 FROM jobs j JOIN personal_text_approvals a ON a.job_id=j.job_id AND a.quote_id=j.quote_id
 JOIN personal_trial_holds h ON h.job_id=j.job_id AND h.quote_id=j.quote_id
 JOIN personal_invites i ON i.invite_id=h.invite_id AND i.buyer=j.owner_id
 JOIN quotes q ON q.quote_id=j.quote_id JOIN quote_execution_plans p ON p.quote_id=q.quote_id AND p.target_node_id=i.node_id
 JOIN nodes n ON n.node_id=i.node_id AND n.environment='dev'
 JOIN quote_metering m ON m.quote_id=q.quote_id AND m.owner_id=j.owner_id AND m.requester_id=j.submitting_user_id
 JOIN job_usage_facts u ON u.job_id=j.job_id JOIN job_settlements s ON s.job_id=j.job_id
 JOIN job_response_commits c ON c.job_id=j.job_id JOIN ledger_transactions t ON t.transaction_id=s.transaction_id
 WHERE j.settlement_state='settled';

CREATE FUNCTION guard_personal_resolution() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE original text;
BEGIN
    SELECT requester INTO original FROM personal_delivery_reviews WHERE job_id=NEW.job_id FOR UPDATE;
    IF original IS DISTINCT FROM NEW.requester OR (NEW.action='resolved' AND NOT EXISTS(
       SELECT FROM personal_review_positions p JOIN personal_trial_receipts r USING(job_id)
       WHERE p.job_id=NEW.job_id AND p.party='requester' AND p.position='agree'
         AND p.author=original AND r.verified
    )) THEN RAISE EXCEPTION 'invalid resolution' USING ERRCODE='23514'; END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER personal_resolution_check BEFORE INSERT ON personal_review_closures
    FOR EACH ROW EXECUTE FUNCTION guard_personal_resolution();

CREATE INDEX personal_review_chronology ON personal_delivery_reviews(opened_at DESC,ticket DESC);
CREATE VIEW personal_review_dialogue AS
  SELECT r.job_id, r.ticket, r.opened_at, x.buyer, x.provider, r.requester,
    jsonb_build_object('ticket',r.ticket::text,'category',r.category,
      'opened',floor(extract(epoch FROM r.opened_at))::bigint::text,
      'input_units',x.input_units::text,'output_units',x.output_units::text,
      'input_price',x.input_price::text,'output_price',x.output_price::text,
      'maximum',x.reserved::text,'charge',x.charge::text,
      'provider_pending',x.provider_pending::text,'platform_fee',x.platform_fee::text,
      'price_version',x.price_version,'verified',x.verified,
      'supplier_position',s.position,'requester_position',b.position,
      'answered',floor(extract(epoch FROM s.recorded_at))::bigint::text,
      'decided',floor(extract(epoch FROM b.recorded_at))::bigint::text,
      'state',CASE WHEN c.action IS NOT NULL THEN c.action
                   WHEN b.position='contest' THEN 'contested'
                   WHEN s.position IS NOT NULL THEN 'answered'
                   ELSE 'awaiting_supplier' END) AS evidence
  FROM personal_delivery_reviews r
  JOIN personal_trial_receipts x ON r.job_id=x.job_id AND r.requester=x.requester
  LEFT JOIN personal_review_positions s ON s.job_id=r.job_id AND s.party='supplier'
  LEFT JOIN personal_review_positions b ON b.job_id=r.job_id AND b.party='requester'
  LEFT JOIN personal_review_closures c ON c.job_id=r.job_id
  WHERE r.disposition='needs_review' AND x.buyer<>x.provider;
