-- Serialize new quote, submit and start decisions with the supplier's own price floor.
CREATE TABLE provider_rate_locks(
 node_id text PRIMARY KEY REFERENCES nodes(node_id), generation bigint NOT NULL DEFAULT 0 CHECK(generation>=0)
);
INSERT INTO provider_rate_locks(node_id) SELECT node_id FROM nodes;
CREATE FUNCTION initialize_provider_rate_lock() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN INSERT INTO provider_rate_locks(node_id) VALUES(NEW.node_id); RETURN NEW; END $$;
CREATE TRIGGER initialize_provider_rate_lock AFTER INSERT ON nodes FOR EACH ROW EXECUTE FUNCTION initialize_provider_rate_lock();

CREATE TABLE provider_rate_revisions(
 node_id text NOT NULL REFERENCES provider_rate_locks,execution_profile_id text NOT NULL REFERENCES reviewed_execution_profiles,
 modality text NOT NULL CHECK(modality IN('text','transcription')),revision bigint NOT NULL CHECK(revision>0),
 owner_id text NOT NULL REFERENCES owners,actor_id text NOT NULL REFERENCES users,request_key text NOT NULL,
 request_digest text NOT NULL CHECK(request_digest ~ '^[a-f0-9]{64}$'),
 minimum_first bigint NOT NULL CHECK(minimum_first>=0),minimum_output bigint NOT NULL CHECK(minimum_output>=0),
 CHECK(modality='text' OR minimum_output=0),
 PRIMARY KEY(node_id,execution_profile_id,modality,owner_id,revision),UNIQUE(owner_id,actor_id,request_key)
);
CREATE TRIGGER keep_provider_rate_revision BEFORE UPDATE OR DELETE ON provider_rate_revisions FOR EACH ROW EXECUTE FUNCTION forbid_ledger_mutation();
CREATE TRIGGER retain_provider_rate_revision BEFORE TRUNCATE ON provider_rate_revisions FOR EACH STATEMENT EXECUTE FUNCTION forbid_ledger_mutation();

CREATE FUNCTION provider_rate_allows(node_key text,profile_key text,kind text,first_rate bigint,output_rate bigint,fee integer)
RETURNS boolean LANGUAGE sql STABLE STRICT AS $$
 SELECT coalesce((SELECT first_rate::numeric*(10000-fee)>=minimum_first::numeric*10000
                     AND output_rate::numeric*(10000-fee)>=minimum_output::numeric*10000
    FROM provider_rate_revisions WHERE node_id=node_key AND execution_profile_id=profile_key AND modality=kind
      AND owner_id=(SELECT owner_id FROM nodes WHERE node_id=node_key)
    ORDER BY revision DESC LIMIT 1),true)
$$;
CREATE FUNCTION require_provider_rate(node_key text,profile_key text,kind text,first_rate bigint,output_rate bigint,fee integer)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
 PERFORM generation FROM provider_rate_locks WHERE node_id=node_key FOR SHARE;
 IF NOT FOUND OR NOT provider_rate_allows(node_key,profile_key,kind,first_rate,output_rate,fee) THEN
   RAISE EXCEPTION 'offer below supplier minimum' USING ERRCODE='OA105',CONSTRAINT='provider_minimum_net_rate';
 END IF;
END $$;
CREATE FUNCTION guard_issued_provider_rate() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE p record;
BEGIN
 IF TG_TABLE_NAME='quote_metering' THEN
   SELECT node_id,execution_profile_id INTO STRICT p FROM text_prices WHERE price_version=NEW.price_version;
   PERFORM require_provider_rate(p.node_id,p.execution_profile_id,'text',NEW.input_price,NEW.output_price,NEW.fee_bps);
 ELSE
   SELECT node_id,execution_profile_id INTO STRICT p FROM transcription_prices WHERE price_version=NEW.price_version;
   PERFORM require_provider_rate(p.node_id,p.execution_profile_id,'transcription',NEW.price_per_minute,0,NEW.fee_bps);
 END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER guard_text_quote_supplier_rate BEFORE INSERT ON quote_metering FOR EACH ROW EXECUTE FUNCTION guard_issued_provider_rate();
CREATE TRIGGER guard_audio_quote_supplier_rate BEFORE INSERT ON transcription_quote_terms FOR EACH ROW EXECUTE FUNCTION guard_issued_provider_rate();

CREATE FUNCTION require_frozen_provider_rate(quote_key text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE term record;
BEGIN
 FOR term IN SELECT p.node_id,p.execution_profile_id,'text' AS mode,m.input_price AS first_rate,m.output_price AS output_rate,m.fee_bps
   FROM quote_metering m JOIN text_prices p USING(price_version) WHERE m.quote_id=quote_key
   UNION ALL SELECT p.node_id,p.execution_profile_id,'transcription',t.price_per_minute,0,t.fee_bps
   FROM transcription_quote_terms t JOIN transcription_prices p USING(price_version) WHERE t.quote_id=quote_key
 LOOP
   PERFORM require_provider_rate(term.node_id,term.execution_profile_id,term.mode,term.first_rate,term.output_rate,term.fee_bps);
 END LOOP;
END $$;
CREATE FUNCTION guard_provider_job_rate() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE quote_key text;
BEGIN
 IF TG_TABLE_NAME='jobs' THEN quote_key:=NEW.quote_id;
 ELSE SELECT quote_id INTO STRICT quote_key FROM jobs WHERE job_id=NEW.job_id; END IF;
 PERFORM require_frozen_provider_rate(quote_key);
 RETURN NEW;
END $$;
CREATE TRIGGER guard_new_job_supplier_rate BEFORE INSERT ON jobs FOR EACH ROW EXECUTE FUNCTION guard_provider_job_rate();
CREATE TRIGGER guard_new_attempt_supplier_rate BEFORE INSERT ON worker_execution_attempts FOR EACH ROW EXECUTE FUNCTION guard_provider_job_rate();
CREATE TRIGGER guard_start_supplier_rate BEFORE UPDATE OF state ON worker_execution_attempts
 FOR EACH ROW WHEN (OLD.state='offered' AND NEW.state='started') EXECUTE FUNCTION guard_provider_job_rate();


CREATE VIEW provider_owned_offers AS
 SELECT n.owner_id,p.node_id,p.execution_profile_id,e.model_version_id,'text'::text AS modality,p.price_version,
        p.input_price AS first_rate,p.output_price AS output_rate,p.fee_bps,p.enabled
 FROM text_prices p JOIN nodes n USING(node_id) JOIN reviewed_execution_profiles e USING(execution_profile_id)
 UNION ALL
 SELECT n.owner_id,p.node_id,p.execution_profile_id,e.model_version_id,'transcription',p.price_version,p.price_per_minute,0,p.fee_bps,p.enabled
 FROM transcription_prices p JOIN nodes n USING(node_id) JOIN reviewed_execution_profiles e USING(execution_profile_id);

CREATE FUNCTION validate_provider_rate_revision() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE previous bigint;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM provider_owned_offers o WHERE o.owner_id=NEW.owner_id AND o.node_id=NEW.node_id
      AND o.execution_profile_id=NEW.execution_profile_id AND o.modality=NEW.modality) THEN
    RAISE EXCEPTION 'no original supplier offer' USING ERRCODE='23514';
 END IF;
 UPDATE provider_rate_locks SET generation=generation+1 WHERE node_id=NEW.node_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'absent supplier rate lock'; END IF;
 SELECT coalesce(max(revision),0) INTO previous FROM provider_rate_revisions
   WHERE node_id=NEW.node_id AND execution_profile_id=NEW.execution_profile_id AND modality=NEW.modality AND owner_id=NEW.owner_id;
 IF NEW.revision<>previous+1 THEN RAISE EXCEPTION 'stale supplier rate revision' USING ERRCODE='40001'; END IF;
 RETURN NEW;
END $$;
CREATE TRIGGER validate_provider_rate_revision BEFORE INSERT ON provider_rate_revisions
 FOR EACH ROW EXECUTE FUNCTION validate_provider_rate_revision();
