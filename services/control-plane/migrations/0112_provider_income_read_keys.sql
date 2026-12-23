-- Keep old clients and running pre-112 servers on their original credential inventory.
CREATE TABLE public.provider_income_keys (
    LIKE public.personal_automation_keys INCLUDING ALL,
    FOREIGN KEY (user_id) REFERENCES public.users,
    FOREIGN KEY (owner_id) REFERENCES public.owners,
    FOREIGN KEY (user_id,rotated_from) REFERENCES public.provider_income_keys(user_id,key_id) DEFERRABLE INITIALLY DEFERRED
);
ALTER TABLE public.provider_income_keys DROP CONSTRAINT personal_automation_keys_scope_check;
ALTER TABLE public.provider_income_keys ADD CHECK (scope='earnings:read');
CREATE TRIGGER protect_provider_key BEFORE UPDATE OR DELETE ON public.provider_income_keys
    FOR EACH ROW EXECUTE FUNCTION public.protect_personal_key();
CREATE TRIGGER protect_provider_key_history BEFORE TRUNCATE ON public.provider_income_keys
    FOR EACH STATEMENT EXECUTE FUNCTION public.forbid_ledger_mutation();
CREATE TRIGGER guard_provider_key_issue BEFORE INSERT OR UPDATE ON public.provider_income_keys
    FOR EACH ROW WHEN (NEW.revoked_unix IS NULL AND NEW.verifier IS NOT NULL)
    EXECUTE FUNCTION orange_authority.guard_owner_write();

CREATE FUNCTION public.retire_previous_income_key() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog,pg_temp AS $$
DECLARE original public.provider_income_keys%ROWTYPE;
BEGIN
    SELECT * INTO original FROM public.provider_income_keys WHERE user_id=NEW.user_id AND owner_id=NEW.owner_id
        AND key_id=NEW.rotated_from FOR UPDATE;
    IF NOT FOUND OR original.revoked_unix IS NOT NULL OR original.expires_unix<=floor(extract(epoch FROM clock_timestamp())) THEN
        RAISE EXCEPTION 'predecessor is not eligible for replacement' USING ERRCODE='OA073';
    END IF;
    UPDATE public.provider_income_keys SET revoked_unix=floor(extract(epoch FROM clock_timestamp()))
        WHERE user_id=NEW.user_id AND key_id=NEW.rotated_from;
    RETURN NEW;
END $$;
CREATE TRIGGER retire_previous_income_key AFTER INSERT ON public.provider_income_keys
    FOR EACH ROW WHEN (NEW.rotated_from IS NOT NULL) EXECUTE FUNCTION public.retire_previous_income_key();

CREATE FUNCTION public.withdraw_disabled_income_keys() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
BEGIN
    IF TG_RELID='public.users'::regclass THEN
        UPDATE public.provider_income_keys SET revoked_unix=floor(extract(epoch FROM clock_timestamp()))
            WHERE user_id=OLD.user_id AND revoked_unix IS NULL;
    ELSIF TG_RELID='public.owners'::regclass THEN
        UPDATE public.provider_income_keys SET revoked_unix=floor(extract(epoch FROM clock_timestamp()))
            WHERE owner_id=OLD.owner_id AND revoked_unix IS NULL;
    ELSE
        RAISE EXCEPTION 'unexpected credential withdrawal trigger' USING ERRCODE='42501';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER withdraw_disabled_income_keys AFTER UPDATE ON public.users FOR EACH ROW
    WHEN ((OLD.active AND NOT NEW.active) OR OLD.personal_owner_id IS DISTINCT FROM NEW.personal_owner_id)
    EXECUTE FUNCTION public.withdraw_disabled_income_keys();
CREATE TRIGGER withdraw_inactive_owner_income_keys AFTER UPDATE ON public.owners FOR EACH ROW
    WHEN (OLD.state='active' AND NEW.state<>'active') EXECUTE FUNCTION public.withdraw_disabled_income_keys();
REVOKE ALL ON FUNCTION public.withdraw_disabled_income_keys() FROM PUBLIC;
