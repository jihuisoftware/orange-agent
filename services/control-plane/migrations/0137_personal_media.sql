-- Only uploads created through a dedicated personal media grant are visible.
ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity','text:result','text:cancel','text:stream','media:manage'));

CREATE TABLE public.personal_media_uploads(
    artifact_id text PRIMARY KEY REFERENCES public.artifact_uploads(artifact_id),
    user_id text NOT NULL REFERENCES public.users(user_id),
    owner_id text NOT NULL REFERENCES public.owners(owner_id),
    ordinal bigint GENERATED ALWAYS AS IDENTITY UNIQUE
);
CREATE INDEX personal_media_owner_page ON public.personal_media_uploads(owner_id,user_id,ordinal DESC);
CREATE TRIGGER immutable_personal_media BEFORE UPDATE OR DELETE ON public.personal_media_uploads
    FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
