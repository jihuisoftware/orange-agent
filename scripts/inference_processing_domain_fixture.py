"""Exercise managed and legacy inference admission on a completely private database."""
import uuid


def mark_session(sql, node):
    # Emulate only the trusted gateway registration row for this SQL-level matrix.
    sql(f"""INSERT INTO worker_inference_route_sessions(node_id,gateway_instance_id,session_id,connection_epoch,certificate_sha256)
        SELECT node_id,gateway_instance_id,session_id,connection_epoch,certificate_sha256 FROM worker_sessions WHERE node_id='{node}'
        ON CONFLICT(node_id) DO UPDATE SET gateway_instance_id=excluded.gateway_instance_id,session_id=excluded.session_id,
            connection_epoch=excluded.connection_epoch,certificate_sha256=excluded.certificate_sha256""")


def verify(sql, writer, revoke_during_read):
    account, provider, user, node, other = ("residency-buyer","residency-supplier","residency-user","residency-node","residency-other")
    cert="d"*64
    site=str(uuid.uuid4())
    sql(f"""INSERT INTO owners(owner_id) VALUES('{account}'),('{provider}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{user}','test','recipient','{provider}');
        INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES
            ('{node}','{provider}','dev','jp','online'),('{other}','{provider}','dev','hk','online');
        INSERT INTO worker_credentials(certificate_sha256,node_id,enrollment_user_id,not_before,expires_at)
            VALUES('{cert}','{node}','{user}',now()-interval '1 day',now()+interval '2 days');
        INSERT INTO worker_sessions(node_id,gateway_instance_id,connection_epoch,session_id,certificate_sha256,capabilities_digest,last_seen_at,expires_at)
            VALUES('{node}','gateway',1,'site-session','{cert}',repeat('a',64),now(),now()+interval '1 hour');
        INSERT INTO wallets(owner_id,gift) VALUES('{account}',20);
        INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('residency-budget','{account}','test',20);
        WITH pin AS (INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
             VALUES('residency-profile','fixture-model',repeat('b',64),repeat('c',64)) RETURNING *)
          INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
              SELECT execution_profile_id,model_version_id,model_sha256,execution_profile_digest FROM pin;
        SELECT orange_authority.hold('{account}',0,repeat('a',64));""")
    def policy(version, regions):
        return f"INSERT INTO orange_authority.inference_policies VALUES('{account}','us',{version},'dev',{regions}::text[],repeat('c',64))"
    sql(policy(1,"ARRAY['jp','jp']"),refuse="OA073")
    sql(policy(1,"ARRAY['jp']"))
    sql(f"SELECT orange_authority.activate('{account}',0,repeat('a',64),'us',1,'{writer}',repeat('b',64))")
    sql(policy(2,"ARRAY['hk']"),refuse="OA073")
    def candidate(target):
        return sql(f"SELECT public.orange_inference_candidate('{account}','{target}')",writer)
    def quote(q, duration="5 minutes", target=node, refusal=None):
        sql(f"""BEGIN; INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                VALUES('{q}','{account}','residency-budget','inv-{q}',repeat('e',64),'fixture',2,now()+interval '1 hour');
            INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline)
                VALUES('{q}','{target}','residency-profile',repeat('e',64),now()+interval '{duration}'); COMMIT;""",writer,refuse=refusal)
        if refusal:assert sql(f"SELECT count(*) FROM quotes WHERE quote_id='{q}'")=="0"
    def attest(identity, target, domain, cert_value=cert, owner=provider, refusal=None):
        sql(f"""INSERT INTO orange_authority.processing_sites VALUES('{identity}','{target}','{owner}','{cert_value}','dev','{domain}',repeat('f',64),
            now()-interval '1 minute',now()+interval '1 hour',NULL)""",refuse=refusal)
    assert candidate(node)=="f"
    quote("unverified",refusal="OA074")
    attest(str(uuid.uuid4()),other,"hk",refusal="OA073")
    attest(str(uuid.uuid4()),node,"hk",refusal="OA073")
    attest(str(uuid.uuid4()),node,"jp",owner=account,refusal="OA073")
    attest(site,node,"jp")
    assert candidate(node)=="f"
    quote("old-gateway",refusal="OA074")
    mark_session(sql,node)
    # The excluded HK and staging/JP recipients have the same quality of evidence
    # as the admitted JP recipient. Only the owner's policy separates them.
    sql(f"INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('residency-staging','{provider}','staging','jp','online')")
    for peer, location, environment, fingerprint in [(other,"hk","dev","e"*64),("residency-staging","jp","staging","f"*64)]:
        sql(f"""INSERT INTO worker_credentials(certificate_sha256,node_id,enrollment_user_id,not_before,expires_at)
                VALUES('{fingerprint}','{peer}','{user}',now()-interval '1 day',now()+interval '2 days');
            INSERT INTO worker_sessions(node_id,gateway_instance_id,connection_epoch,session_id,certificate_sha256,capabilities_digest,last_seen_at,expires_at)
                VALUES('{peer}','gateway',1,'s-{peer}','{fingerprint}',repeat('a',64),now(),now()+interval '1 hour');
            INSERT INTO orange_authority.processing_sites VALUES('{uuid.uuid4()}','{peer}','{provider}','{fingerprint}','{environment}','{location}',repeat('f',64),
                now()-interval '1 minute',now()+interval '1 hour',NULL)""")
        mark_session(sql,peer)
    sql("""INSERT INTO owners(owner_id) VALUES('hk-customer');
        SELECT orange_authority.hold('hk-customer',0,repeat('a',64));
        INSERT INTO orange_authority.inference_policies VALUES('hk-customer','hk',1,'dev',ARRAY['hk'],repeat('a',64));""")
    sql(f"SELECT orange_authority.activate('hk-customer',0,repeat('a',64),'hk',1,'{writer}',repeat('b',64))")
    assert sql(f"SELECT public.orange_inference_candidate('hk-customer','{other}')",writer)=="t"
    assert candidate("residency-staging")=="f"
    quote("wrong-environment",target="residency-staging",refusal="OA074")
    assert candidate(node)=="t" and candidate(other)=="f"
    sql(f"UPDATE nodes SET owner_id='{account}' WHERE node_id='{node}'")
    assert candidate(node)=="f"
    sql(f"UPDATE nodes SET owner_id='{provider}' WHERE node_id='{node}'")
    assert candidate(node)=="f"
    assert sql(f"SELECT revoked_at IS NOT NULL FROM orange_authority.processing_sites WHERE evidence_id='{site}'")=="t"
    site=str(uuid.uuid4());attest(site,node,"jp")
    assert candidate(node)=="t"
    sql(f"UPDATE worker_credentials SET active=false WHERE node_id='{other}'")
    assert sql(f"SELECT count(*) FROM orange_authority.processing_sites WHERE node_id='{other}' AND revoked_at IS NULL")=="0"
    quote("too-long","2 hours",refusal="OA074")
    quote("wrong-domain",target=other,refusal="OA074")
    quote("first-allowed");quote("unconsumed")
    def new_job(q, refusal=None):
        sql(f"""INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,
              held_gift,held_earned,held_purchased) VALUES('job-{q}','{account}','residency-budget','inv-{q}','primary','{q}',repeat('e',64),'queued',2,2,0,0)""",writer,refuse=refusal)
    new_job("first-allowed")
    sql(f"""INSERT INTO artifact_capacity(root_id,byte_limit,record_limit) VALUES('residency-assets',100,2);
        INSERT INTO artifacts(artifact_id,version_id,root_id,owner_id,creator_id,sha256,size_bytes,media_type)
        VALUES('residency-file','residency-version','residency-assets','{account}','{user}',repeat('a',64),1,'application/json')""")
    def live(q, cert_value):
        return sql(f"SELECT public.orange_inference_quote_live('{q}','{node}','{cert_value}')",writer)
    assert live("first-allowed",cert)=="t" and live("first-allowed","a"*64)=="f"
    sql(f"""INSERT INTO worker_execution_attempts(attempt_id,job_id,command_id,node_id,session_id,connection_epoch,policy_generation,
        lease_id,lease_expires_at,ack_deadline,payload_digest,assignment) VALUES('res-attempt','job-first-allowed','res-cmd','{node}',
        'site-session',1,0,'res-lease',now()+interval '40 seconds',now()+interval '5 seconds',repeat('a',64),'')""",writer)
    def bearer(attempt,peer,expiry,refusal=None):
        sql(f"""INSERT INTO worker_input_download_grants(attempt_id,artifact_id,version_id,session_id,node_id,certificate_sha256,
            command_id,lease_id,connection_epoch,fencing_token,provider_version,expires_unix)
            SELECT a.attempt_id,'residency-file','residency-version',a.session_id,'{peer}',repeat('d',64),
                   a.command_id,a.lease_id,a.connection_epoch,a.fencing_token,'fixture-v',floor(extract(epoch FROM now()))::bigint+({expiry})
              FROM worker_execution_attempts a WHERE a.attempt_id='{attempt}'""",writer,refuse=refusal)
    bearer("res-attempt",node,60,"OA075")
    assert sql("SELECT count(*) FROM worker_input_download_grants WHERE attempt_id='res-attempt'")=="0"
    revoke_during_read(f"SELECT public.orange_inference_quote_live('first-allowed','{node}','{cert}')",
                       f"UPDATE orange_authority.processing_sites SET revoked_at=now() WHERE evidence_id='{site}'")
    assert candidate(node)=="f" and live("first-allowed",cert)=="f"
    new_job("unconsumed","OA074")
    assert sql("SELECT state FROM worker_execution_attempts WHERE attempt_id='res-attempt'")=="unknown"
    assert sql("SELECT count(*) FROM worker_execution_events WHERE attempt_id='res-attempt' AND kind='processing_route.withdrawn_unknown'")=="1"
    sql("UPDATE worker_execution_attempts SET state='offered',last_sent_at=now() WHERE attempt_id='res-attempt'",writer,refuse="OA074")
    sql("""UPDATE worker_execution_attempts SET state='started',ack_digest=repeat('a',64),execution_journal_id='j',
        broker_grant_id='grant',broker_epoch=1,slot_generation=1 WHERE attempt_id='res-attempt'""",writer,refuse="OA074")
    sql("UPDATE worker_execution_attempts SET state='unknown' WHERE attempt_id='res-attempt'",writer)
    assert sql("SELECT state FROM worker_execution_attempts WHERE attempt_id='res-attempt'")=="unknown"
    replacement=str(uuid.uuid4());attest(replacement,node,"jp")
    assert candidate(node)=="t" and live("first-allowed",cert)=="f"
    new_job("unconsumed","OA074")
    quote("replacement");new_job("replacement")
    assert live("replacement",cert)=="t"
    sql(f"UPDATE worker_sessions SET session_id='legacy-reconnect',connection_epoch=2 WHERE node_id='{node}'")
    assert candidate(node)=="f" and live("replacement",cert)=="f"
    # Old persisted links remain a separate barrier even with a valid new writer and policy.
    for legacy,peer,cutoff in [("old-live",other,900),("old-expired","residency-staging",-1)]:
        sql(f"""INSERT INTO owners(owner_id) VALUES('{legacy}'); INSERT INTO wallets(owner_id) VALUES('{legacy}');
            INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{legacy}','{legacy}','scope',0);
            INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                VALUES('{legacy}','{legacy}','{legacy}','inv',repeat('f',64),'fixture',0,now()+interval '1 minute');
            INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased)
                VALUES('{legacy}','{legacy}','{legacy}','inv','primary','{legacy}',repeat('f',64),'queued',0,0,0,0);
            INSERT INTO worker_execution_attempts(attempt_id,job_id,command_id,node_id,session_id,connection_epoch,policy_generation,lease_id,lease_expires_at,ack_deadline,payload_digest,assignment)
                VALUES('{legacy}','{legacy}','cmd-{legacy}','{peer}','legacy',1,0,'lease-{legacy}',now()+interval '40 seconds',now()+interval '5 seconds',repeat('a',64),'');""",writer)
        bearer(legacy,peer,cutoff)
        sql(f"SELECT orange_authority.hold('{legacy}',0,repeat('a',64))")
        sql(f"SELECT orange_authority.activate('{legacy}',0,repeat('a',64),'us',1,'{writer}',repeat('b',64))",refuse="OA076" if cutoff>0 else None)
        assert sql(f"SELECT state FROM orange_authority.bindings WHERE owner_id='{legacy}'")==("fenced" if cutoff>0 else "active")
    return dict(bearer_creation_refused="OA075",live_legacy_url_blocks_activation="OA076",expired_prior_url_allows_activation=True,unverified_node_denied=True,certificate_and_domain_matched=True,legacy_gateway_denied=True,
                reviewed_cross_domain="us-to-jp",longer_than_evidence_denied=True,revocation_blocks_new_job_and_start=True,
                replacement_evidence_does_not_revive_quote=True,unknown_slot_retained=True,foreign_recipient_denied=True,other_owner_same_hk_allowed=True,wrong_environment_denied=True,withdrawal_serialized_with_read=True)


def verify_authenticated_submission(sql, writer, binary, dsn, config, root):
    """Use the production User API. Worker session/site records and the issued quote are fixtures."""
    import hashlib
    import json
    import os
    from pathlib import Path
    import runpy
    import secrets
    from platform_package_smoke import listening
    request=runpy.run_path(str(Path(__file__).with_name("check-api-readiness.py")))["request"]
    owner="residency-buyer";node="residency-node";actor=str(uuid.uuid4())
    token=secrets.token_hex(32);csrf=secrets.token_hex(32)
    cookie={"Cookie":"__Host-orange-user="+token,"X-CSRF-Token":csrf,"Origin":json.loads(config.read_bytes())["user_origin"],"Content-Type":"application/json"}
    sql(f"""INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{actor}','test','residency-buyer','{owner}');
        INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
          SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{uuid.uuid4()}','{actor}','{csrf}',t,t+900,t+1800
          FROM (SELECT floor(extract(epoch FROM now()))::bigint t) c;
        """)
    mark_session(sql,node)
    def order(q):
        sql(f"""BEGIN; INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                VALUES('{q}','{owner}','residency-budget','i-{q}',repeat('e',64),'fixture',2,now()+interval '30 minutes');
            INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline)
                VALUES('{q}','{node}','residency-profile',repeat('e',64),now()+interval '5 minutes'); COMMIT;""",writer)
        return dict(root_budget_id="residency-budget",invocation_id="i-"+q,purpose="primary",quote_id=q,request_projection_digest="e"*64)
    def facts():
        return sql(f"""SELECT gift,reserved_gift,(SELECT count(*) FROM jobs WHERE owner_id='{owner}'),
            (SELECT count(*) FROM ledger_transactions WHERE owner_id='{owner}') FROM wallets WHERE owner_id='{owner}'""")
    original, unused=order("api-routed"),order("api-will-be-revoked")
    objects=root/"domain-route-objects";objects.mkdir(mode=0o700)
    env=dict(PATH=os.defpath,ORANGE_ENV="development",ORANGE_USER_CONFIG_FILE=str(config),DATABASE_URL=dsn(writer),
             ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=str(objects))
    with listening(binary,env,"User API") as service:
        def post(key,body,status,extra=""):
            code,meta,raw=request(service,"/api/v1/owners/"+owner+"/jobs"+extra,"POST",{**cookie,"Idempotency-Key":key},body)
            response=json.loads(raw);assert code==status,(code,response.get("code"))
            assert meta["cache-control"]=="no-store"
            return response
        start=facts();receipt=post("api-routed",original,200)
        frozen=facts();assert frozen!=start and post("api-routed",original,200)==receipt and facts()==frozen
        sql(f"UPDATE orange_authority.processing_sites SET revoked_at=now() WHERE node_id='{node}' AND revoked_at IS NULL")
        refusal=post("api-denied",unused,409)
        assert refusal["code"]=="INFERENCE_ROUTE_UNAVAILABLE" and refusal["retry_class"]=="requote"
        assert facts()==frozen and sql("SELECT count(*) FROM idempotency WHERE key='api-denied'")=="0"
        assert post("api-routed",original,200)==receipt
        path="/"+receipt["job_id"]+"/cancel"
        returned=post("api-routed-cancel",{},200,path)
        assert returned["execution_state"]=="cancelled" and post("api-routed-cancel",{},200,path)==returned
        assert facts().split("|")[:2]==start.split("|")[:2]
    return dict(accepted_once=True,after_revocation=refusal["code"],failed_job_has_no_hold=True,release_once=True)
