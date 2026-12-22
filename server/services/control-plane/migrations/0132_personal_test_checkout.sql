ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test'));

-- Keep historical orders outside the new, narrower desktop capability.
CREATE TABLE public.personal_test_checkouts (
    order_id text PRIMARY KEY REFERENCES public.test_checkout_orders(order_id)
);
CREATE TRIGGER immutable_personal_test_checkout BEFORE UPDATE OR DELETE
    ON public.personal_test_checkouts FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
