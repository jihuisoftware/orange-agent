"""Preserve 108 Job receipts and balances, fencing only pre-existing managed Worker effects."""
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import uuid

from platform_package_smoke import listening

ROOT=Path(__file__).resolve().parents[1]
request=runpy.run_path(str(ROOT/"scripts/check-api-readiness.py"))["request"]


def verify(sql,start,wait_for,wait_process,children,root,dsn,old_api,new_api,migrate,role,config):
    assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="108"
    history="SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE success AND version<=108 ORDER BY version"
    original_checksums=sql(history)
    assert len(original_checksums.splitlines())==108
    tenants=["old-bound","old-local"]
    sql(f"""GRANT USAGE,CREATE ON SCHEMA public TO {role};
        GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO {role};
        GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO {role};
        WITH pin AS (INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
            VALUES('old-profile','fixture-model',repeat('a',64),repeat('b',64)) RETURNING *)
            INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
            SELECT execution_profile_id,model_version_id,model_sha256,execution_profile_digest FROM pin;""")
    headers={}
    origin=json.loads(config.read_bytes())["user_origin"]
    for owner in tenants:
        token,csrf=secrets.token_hex(32),secrets.token_hex(32)
        sql(f"""BEGIN; INSERT INTO owners(owner_id) VALUES('{owner}');
            INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{owner}','fixture','{owner}','{owner}');
            INSERT INTO wallets(owner_id,gift) VALUES('{owner}',10);
            INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('open-{owner}','open-{owner}','{owner}');
            INSERT INTO ledger_entries VALUES('open-{owner}','{owner}:gift:available',10),('open-{owner}','fixture:opening',-10);
            INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('root-{owner}','{owner}','scope',10);
            INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{uuid.uuid4()}','{owner}','{csrf}',t,t+900,t+1800
                FROM (SELECT floor(extract(epoch FROM now()))::bigint t) c; COMMIT;""")
        headers[owner]={"Cookie":"__Host-orange-user="+token,"Origin":origin,"Content-Type":"application/json","X-CSRF-Token":csrf}
    sql(f"SELECT orange_authority.hold('old-bound',0,repeat('a',64)); SELECT orange_authority.activate('old-bound',0,repeat('a',64),'us',1,'{role}',repeat('b',64));")
    objects=root/"old-user-objects";objects.mkdir(mode=0o700)
    env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=dsn(role),ORANGE_USER_CONFIG_FILE=str(config),
             ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=str(objects))
    accepted=[]
    with listening(old_api,env,"User API") as old:
        for idx,(owner,state) in enumerate([("old-bound","offered"),("old-bound","started"),("old-local","started")]):
            cert=hashlib.sha256(f"fixture-{idx}".encode()).hexdigest()
            sql(f"""BEGIN; INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('n{idx}','old-local','dev','us','online');
                INSERT INTO worker_credentials(certificate_sha256,node_id,enrollment_user_id,not_before,expires_at)
                    VALUES('{cert}','n{idx}','old-local',now()-interval '1 minute',now()+interval '1 hour');
                INSERT INTO worker_sessions(node_id,gateway_instance_id,connection_epoch,session_id,certificate_sha256,capabilities_digest,last_seen_at,expires_at)
                    VALUES('n{idx}','prior-gateway',1,'s{idx}','{cert}',repeat('c',64),now(),now()+interval '10 minutes');
                INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                    VALUES('q{idx}','{owner}','root-{owner}','inv{idx}',repeat('d',64),'fixture',2,now()+interval '1 hour');
                INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline)
                    VALUES('q{idx}','n{idx}','old-profile',repeat('d',64),now()+interval '10 minutes'); COMMIT;""",role)
            body=dict(root_budget_id="root-"+owner,invocation_id=f"inv{idx}",purpose="primary",quote_id=f"q{idx}",request_projection_digest="d"*64)
            key=f"original-{idx}"
            code,_,raw=request(old,f"/api/v1/owners/{owner}/jobs","POST",{**headers[owner],"Idempotency-Key":key},body)
            assert code==200,(code,json.loads(raw).get("code"))
            job=json.loads(raw)["job_id"];accepted.append((owner,key,body,job))
            sql(f"""INSERT INTO worker_execution_attempts(attempt_id,job_id,command_id,node_id,session_id,connection_epoch,policy_generation,
                lease_id,lease_expires_at,ack_deadline,payload_digest,assignment) VALUES('a{idx}','{job}','cmd{idx}','n{idx}','s{idx}',1,0,
                'lease{idx}',now()+interval '40 seconds',now()+interval '10 seconds',repeat('c',64),'');
                INSERT INTO worker_execution_events(event_id,attempt_id,kind) VALUES('offer{idx}','a{idx}','assignment.offered')""",role)
            if state=="started":
                sql(f"""BEGIN; UPDATE worker_execution_attempts SET state='started',ack_digest=repeat('a',64),execution_journal_id='journal{idx}',
                    broker_grant_id='grant{idx}',broker_epoch=1,slot_generation=1 WHERE attempt_id='a{idx}';
                    UPDATE jobs SET execution_state='running' WHERE job_id='{job}';
                    INSERT INTO worker_execution_events(event_id,attempt_id,kind) VALUES('grant{idx}','a{idx}','start.granted'); COMMIT;""",role)
    facts="""SELECT jsonb_build_object('wallets',(SELECT jsonb_agg(to_jsonb(w) ORDER BY owner_id) FROM wallets w),
        'budget',(SELECT jsonb_agg(to_jsonb(b) ORDER BY root_budget_id) FROM budget_roots b),
        'jobs',(SELECT jsonb_agg(to_jsonb(j) ORDER BY job_id) FROM jobs j),'ledger',(SELECT jsonb_agg(to_jsonb(e) ORDER BY transaction_id,account) FROM ledger_entries e),
        'receipt',(SELECT jsonb_agg(to_jsonb(i) ORDER BY owner_id,operation,key) FROM idempotency i),
        'outbox',(SELECT count(*) FROM outbox),'grants',(SELECT count(*) FROM worker_execution_events WHERE kind='start.granted'),
        'sources',(SELECT jsonb_agg(to_jsonb(g) ORDER BY job_id) FROM orange_authority.job_origins g))"""
    before=sql(facts)
    assert sql("SELECT reserved_gift FROM wallets WHERE owner_id='old-bound'")=="4"
    assert sql("SELECT reserved_gift FROM wallets WHERE owner_id='old-local'")=="2"
    signal=start("SELECT pg_advisory_lock(904); SELECT pg_sleep(120);","authority_fixture_dba","old_gateway_upgrade_signal");children.append(signal)
    wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='old_gateway_upgrade_signal' AND wait_event='PgSleep')")
    old_reader=start("""PREPARE peer(text,text) AS SELECT s.*,coalesce((to_jsonb(s)->>'transcription_input_version')::int,0) AS negotiated_audio_input,
        coalesce((to_jsonb(s)->>'transcription_output_version')::int,0) AS negotiated_audio_output,floor(extract(epoch FROM expires_at))::bigint AS expires
        FROM worker_sessions s WHERE certificate_sha256=$1 AND session_id=$2;
        EXECUTE peer(repeat('0',64),'absent'); SELECT pg_advisory_lock(904); EXECUTE peer(repeat('0',64),'absent');
        SELECT string_agg(state,',' ORDER BY attempt_id) FROM worker_execution_attempts;""",role,"old_gateway_reader")
    children.append(old_reader)
    wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='old_gateway_reader' AND wait_event_type='Lock')")
    migrate(new_api)
    assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="110"
    migration=ROOT.parent/"services/control-plane/migrations/0110_inference_processing_domains.sql"
    assert sql("SELECT encode(checksum,'hex') FROM _sqlx_migrations WHERE version=110")==hashlib.sha384(migration.read_bytes()).hexdigest()
    sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='old_gateway_upgrade_signal'")
    carried=wait_process(old_reader).splitlines()[-1]
    assert carried=="unknown,unknown,started", carried
    assert sql(history)==original_checksums and sql(facts)==before
    events="SELECT count(*) FROM worker_execution_events WHERE kind='processing_route.upgrade_unknown'"
    assert sql(events)=="2"
    # The old gateway may still have an authenticated TCP session; its old ACK/renewal cannot restore managed work.
    sql("UPDATE worker_execution_attempts SET state='started',ack_digest=repeat('a',64),execution_journal_id='j',broker_grant_id='old-grant',broker_epoch=1,slot_generation=1 WHERE attempt_id='a0'",role,refuse="OA074")
    sql("UPDATE worker_execution_attempts SET last_sent_at=now() WHERE attempt_id='a2'",role)
    migrate(new_api);assert sql(events)=="2" and sql(facts)==before
    with listening(new_api,env,"User API") as new:
        for owner,key,body,job in accepted:
            code,_,raw=request(new,f"/api/v1/owners/{owner}/jobs","POST",{**headers[owner],"Idempotency-Key":key},body)
            assert code==200 and json.loads(raw)["job_id"]==job
    assert sql(facts)==before
    return dict(installed_previous_schema=108,new_schema=110,old_prepared_query_survived=True,
                managed_offered_and_started_quarantined=2,legacy_started_retained=1,original_jobs_recovered=3,
                financial_snapshot_sha256=hashlib.sha256(before.encode()).hexdigest(),migration_events=2,
                old_start_refused="OA074",repeat_migration_stable=True)
