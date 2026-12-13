ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order'));

-- Only authorize quotes prepared from a single, explicitly uploaded user message.
-- No prompts, raw keys or browser proofs in the authorization records.
CREATE TABLE public.personal_text_reviews (
    quote_id text PRIMARY KEY REFERENCES public.quotes,
    terms_digest text NOT NULL CHECK (terms_digest ~ '^[0-9a-f]{64}$')
);
CREATE TABLE public.personal_text_approvals (
    job_id text PRIMARY KEY REFERENCES public.jobs,
    quote_id text NOT NULL UNIQUE REFERENCES public.personal_text_reviews,
    approval_digest text NOT NULL CHECK (approval_digest ~ '^[0-9a-f]{64}$')
);
CREATE TRIGGER immutable_personal_review BEFORE UPDATE OR DELETE ON public.personal_text_reviews
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE TRIGGER immutable_personal_approval BEFORE UPDATE OR DELETE ON public.personal_text_approvals
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();

-- A fresh grant must review the split before creating any new effect. An
-- already accepted order is recovered by immutable approval digest instead.
CREATE TABLE public.personal_text_previews (
    quote_id text NOT NULL REFERENCES public.personal_text_reviews,
    preview_digest text NOT NULL CHECK (preview_digest ~ '^[0-9a-f]{64}$'),
    PRIMARY KEY (quote_id,preview_digest)
);
CREATE TRIGGER immutable_personal_preview BEFORE UPDATE OR DELETE ON public.personal_text_previews
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
