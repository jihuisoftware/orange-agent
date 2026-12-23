-- The desktop's separate refund consent can only request a test hold or
-- cancel it. No authorization, dispatch or merchant credential is stored here.
ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review','supply:sharing','refund:test'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review','supply:sharing','refund:test'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review','supply:sharing','refund:test'));


CREATE TABLE personal_refund_intents(
    refund_id text PRIMARY KEY REFERENCES test_refund_orders,
    order_id text NOT NULL REFERENCES personal_test_checkouts,
    approval_digest text NOT NULL CHECK(approval_digest ~ '^[0-9a-f]{64}$'),
    requested_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX personal_refund_recovery ON personal_refund_intents(order_id,requested_at DESC,refund_id);
CREATE TRIGGER immutable_personal_refund_intent BEFORE UPDATE OR DELETE ON personal_refund_intents
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
