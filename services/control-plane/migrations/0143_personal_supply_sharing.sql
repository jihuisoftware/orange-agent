-- Supply management cannot publish a model. Require a dedicated short-lived
-- sharing grant for owner-initiated changes and retain their exact receipts.
ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review','supply:sharing'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review','supply:sharing'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage','delivery:review','supply:sharing'));


CREATE TABLE personal_sharing_receipts(
    owner_id text NOT NULL REFERENCES users(personal_owner_id),
    request_id uuid NOT NULL,
    user_id text NOT NULL REFERENCES users,
    action text NOT NULL CHECK(action IN ('grant','publish','withdraw','unlist')),
    source_id uuid NOT NULL,
    request_digest text NOT NULL CHECK(request_digest ~ '^[0-9a-f]{64}$'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY(owner_id,request_id)
);
CREATE TRIGGER personal_sharing_immutable BEFORE UPDATE OR DELETE ON personal_sharing_receipts
    FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
