ALTER TABLE public.user_auth_flows DROP CONSTRAINT user_auth_flows_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity'));
ALTER TABLE public.personal_job_pairings DROP CONSTRAINT personal_job_pairings_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity'));
ALTER TABLE public.personal_job_grants DROP CONSTRAINT personal_job_grants_desktop_scope_check,
    ADD CHECK (desktop_scope IN ('jobs:read','supply:read','supply:manage','supply:interrupt','supply:settings','supply:statement','text:order','checkout:test','wallet:activity'));

-- The transaction owner can be the *buyer* of another user's supply. Index
-- the actual wallet accounts, never counterparties or task payloads. Keep
-- only immutable lookup keys; balances and refund status remain authoritative.
CREATE TABLE public.personal_wallet_activity (
    reference uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    transaction_id text NOT NULL REFERENCES public.ledger_transactions,
    owner_id text NOT NULL REFERENCES public.owners,
    user_id text NOT NULL REFERENCES public.users,
    recorded_at timestamptz NOT NULL,
    UNIQUE(owner_id,transaction_id)
);
CREATE INDEX personal_wallet_activity_page
    ON public.personal_wallet_activity(owner_id,user_id,recorded_at DESC,reference DESC);
CREATE TRIGGER immutable_personal_wallet_activity BEFORE UPDATE OR DELETE
    ON public.personal_wallet_activity FOR EACH ROW EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE TRIGGER immutable_personal_wallet_index BEFORE TRUNCATE
    ON public.personal_wallet_activity FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_ledger_mutation();

CREATE FUNCTION public.wallet_entry_owner(account text) RETURNS text
LANGUAGE sql IMMUTABLE STRICT PARALLEL SAFE SET search_path=pg_catalog,pg_temp AS $$
    SELECT (regexp_match(account,'^(.+):(?:(?:gift|purchased|earned):(?:available|reserved)|earned:pending|purchased:refund-held)$'))[1]
$$;

-- Lock out older writers only for the transactional backfill and trigger
-- installation. A settlement contributes separate rows to the two owners.
LOCK TABLE public.ledger_entries IN SHARE ROW EXCLUSIVE MODE;
INSERT INTO public.personal_wallet_activity(transaction_id,owner_id,user_id,recorded_at)
    SELECT DISTINCT t.transaction_id,u.personal_owner_id,u.user_id,t.created_at
    FROM public.ledger_entries e JOIN public.ledger_transactions t USING(transaction_id)
    JOIN public.users u ON u.personal_owner_id=public.wallet_entry_owner(e.account)
    WHERE e.amount<>0;

CREATE FUNCTION public.capture_personal_wallet_entry() RETURNS trigger LANGUAGE plpgsql
    SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    INSERT INTO public.personal_wallet_activity(transaction_id,owner_id,user_id,recorded_at)
        SELECT t.transaction_id,u.personal_owner_id,u.user_id,t.created_at
        FROM public.ledger_transactions t JOIN public.users u
          ON u.personal_owner_id=public.wallet_entry_owner(NEW.account)
        WHERE t.transaction_id=NEW.transaction_id
        ON CONFLICT(owner_id,transaction_id) DO NOTHING;
    RETURN NEW;
END $$;
CREATE TRIGGER capture_personal_wallet_activity AFTER INSERT ON public.ledger_entries
    FOR EACH ROW WHEN (NEW.amount<>0) EXECUTE FUNCTION public.capture_personal_wallet_entry();
