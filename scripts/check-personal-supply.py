#!/usr/bin/env python3.12
"""Real local OIDC/HTTPS/PG, with isolated device, heartbeat and attempt fixtures."""
import argparse
import concurrent.futures
import json
import os
from pathlib import Path
import runpy
import secrets
import ssl
import subprocess
import sys
import tempfile
import uuid
from urllib.parse import urlsplit,urlencode

from owned_postgres import database
from personal_contribution_cases import exercise_settings, offers
from platform_package_smoke import listening

ROOT=Path(__file__).resolve().parents[1]
H=runpy.run_path(str(ROOT/"scripts/check-personal-pairing.py"))
BASE="/api/v1/automation/supply"


def uid():
    return str(uuid.uuid4())


def connect(ctx,fixture,role):
    prefix,scope={"job":("oj1.","jobs:read"),"supply":("os1.","supply:read"),"supply-control":("oc1.","supply:manage"),"supply-interrupt":("oi1.","supply:interrupt"),"supply-settings":("ow1.","supply:settings")}[role]
    key=uid()
    token=prefix+key+"."+secrets.token_hex(32)
    url="/api/v1/auth/desktop-"+role+"?"+urlencode(dict(grant=key,verifier=H["digest"](token)))
    proof=H["login"](ctx,url,fixture)
    auth={"Authorization":"Bearer "+token}
    target="/api/v1/automation/"+role+"-pairing"
    request=H["request"]
    if role!="job":
        assert request(ctx,"GET",BASE,auth)[0]==401
        assert request(ctx,"POST",target,auth,dict(scope="jobs:read",proof=proof))[0]==422
        assert request(ctx,"POST",H["PAIR"],auth,dict(scope="jobs:read",proof=proof))[0]==401
    response=request(ctx,"POST",target,auth,dict(scope=scope,proof=proof))
    assert response[0]==200,(role,response[0])
    assert json.loads(response[2])["scope"]==scope
    assert request(ctx,"POST",target,auth,dict(scope=scope,proof=proof))[0]==401
    return auth,target


def node_state(sql,owner,user,node="personal-a",state="online",live=True,env="dev"):
    cert=secrets.token_hex(32)
    sql(f"INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('{node}','{owner}','{env}','us','{state}')")
    if not live:return
    sql(f"""INSERT INTO worker_credentials(certificate_sha256,node_id,enrollment_user_id,active,not_before,expires_at)
        VALUES('{cert}','{node}','{user}',true,clock_timestamp()-interval '1 hour',clock_timestamp()+interval '1 hour');
        INSERT INTO worker_sessions(node_id,gateway_instance_id,connection_epoch,session_id,certificate_sha256,
         capabilities_digest,reported_capability_snapshot_id,last_seen_at,expires_at,execution_control_version,renewal_version,
         input_artifacts_version,output_version,cpu_cleanup_version) VALUES
        ('{node}','fixture-gateway',1,'{uid()}','{cert}','{'d'*64}','snapshot',clock_timestamp(),clock_timestamp()+interval '45 seconds',2,1,1,1,1);""")


def attempt(sql,owner,user):
    b,q,i,j=[uid() for _ in range(4)]
    sql(f"""BEGIN;
        INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{b}','{owner}','{b}',500);
        INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
        VALUES('{q}','{owner}','{b}','{i}','{'a'*64}','fixture',0,now()+interval '1 hour');
        INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,
            held_gift,held_earned,held_purchased,submitting_user_id)
        VALUES('{j}','{owner}','{b}','{i}','primary','{q}','{'b'*64}','queued',0,0,0,0,'{user}');
        COMMIT;""")
    return f"""INSERT INTO worker_execution_attempts(attempt_id,command_id,job_id,node_id,session_id,connection_epoch,
        policy_generation,lease_id,lease_expires_at,ack_deadline,payload_digest,assignment)
        SELECT '{uid()}','{uid()}','{j}',node_id,session_id,connection_epoch,0,'{uid()}',clock_timestamp()+interval '40 seconds',
        clock_timestamp()+interval '15 seconds','{'e'*64}','x'::bytea FROM worker_sessions WHERE node_id='personal-a';"""


def interrupt_fixture(sql, owner, user):
    # A metadata-only attempt. There is no real supervisor and no valid
    # cleanup proof. It must stay occupied, including after a lost connection.
    node_state(sql,owner,user,"interrupt-device")
    sql(attempt(sql,owner,user).replace("'personal-a'","'interrupt-device'"))
    sql(f"""BEGIN;
        WITH legacy_fixture AS (INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
            VALUES('interrupt-profile','test-only','{'d'*64}','{'e'*64}')
            RETURNING execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
        INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
            SELECT * FROM legacy_fixture;
        INSERT INTO reviewed_cpu_profiles(execution_profile_id,executable_sha256,model_bytes,context_tokens,startup_timeout_ms)
            VALUES('interrupt-profile','{'a'*64}',1024,4096,30000);
        INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline)
            SELECT j.quote_id,a.node_id,'interrupt-profile','{'a'*64}',clock_timestamp()+interval '3 minutes'
            FROM jobs j JOIN worker_execution_attempts a USING(job_id) WHERE a.node_id='interrupt-device';
        UPDATE worker_execution_attempts SET state='started',ack_digest='fixture',execution_journal_id='journal',
           broker_grant_id='grant',broker_epoch=1,slot_generation=1,start_budget_ms=12000,renewal_sequence=1,
           supervisor_instance_id='fixture-supervisor',lease_expires_at=clock_timestamp()+interval '3 minutes'
           WHERE node_id='interrupt-device';
        UPDATE jobs SET execution_state='running' WHERE job_id IN
            (SELECT job_id FROM worker_execution_attempts WHERE node_id='interrupt-device');
        COMMIT;""")


def verify_interrupted_fixture(sql):
    assert sql("SELECT action,applied_revision FROM personal_supply_changes WHERE node_id='interrupt-device'")=="interrupt|1"
    assert sql("SELECT execution_state,settlement_state FROM jobs JOIN worker_execution_attempts USING(job_id) WHERE node_id='interrupt-device'")=="cancelling|pending"
    for phase in ("started", "unknown"):
        sql(f"UPDATE worker_execution_attempts SET state='{phase}' WHERE node_id='interrupt-device'")
        sql("""DO $$ BEGIN
            UPDATE worker_execution_attempts SET state='closed' WHERE node_id='interrupt-device';
            RAISE EXCEPTION 'interrupted slot reused without cleanup';
            EXCEPTION WHEN SQLSTATE 'OA128' THEN NULL; END $$;""")
    assert sql("SELECT state FROM worker_execution_attempts WHERE node_id='interrupt-device'")=="unknown"
    assert sql("SELECT count(*) FROM job_cleanup_releases")=="0"
    print("PASS current interrupt confirmed, missing cleanup holds both started and unknown attempts, no ledger release",flush=True)


def denied_dispatch(sql,statement):
    sql("DO $$ BEGIN "+statement+" RAISE EXCEPTION 'dispatch was not stopped'; EXCEPTION WHEN SQLSTATE 'OA127' THEN NULL; END $$;")


def exercise(ctx,fixture,sql):
    request=H["request"]
    job,_=connect(ctx,fixture,"job")
    assert request(ctx,"GET",BASE,job)[0]==401
    read,revoke_read=connect(ctx,fixture,"supply")
    control,revoke_control=connect(ctx,fixture,"supply-control")
    interrupt,revoke_interrupt=connect(ctx,fixture,"supply-interrupt")
    assert request(ctx,"DELETE",revoke_control,interrupt)[0]==401
    assert request(ctx,"DELETE",revoke_interrupt,control)[0]==401
    def page(token=control,suffix=""):
        code,headers,data=request(ctx,"GET",BASE+suffix,token)
        assert code==200,code
        assert all(k not in data for k in (b"job_id",b"lease_id",b"session_id",b"certificate",b"assignment"))
        return json.loads(data)
    assert page(read)["scope"]=="supply:read"
    assert page()["data"]==[] and page()["scope"]=="supply:manage"
    assert request(ctx,"GET",H["WHO"],control)[0]==401
    assert request(ctx,"GET",BASE+"?owner=other",control)[0]==422
    assert request(ctx,"GET",BASE,dict(control,Cookie="test=deny"))[0]==401
    owner,user=page()["owner_id"],page()["user_id"]
    foreign=uid()
    sql(f"INSERT INTO owners(owner_id) VALUES('{foreign}')")
    node_state(sql,foreign,user,"hidden",live=False)
    node_state(sql,owner,user,"wrong-environment",live=False,env="staging")
    node_state(sql,owner,user,"personal-pending","pending",False)
    node_state(sql,owner,user,"personal-offline","offline",False)
    node_state(sql,owner,user,"personal-fenced","quarantined")
    node_state(sql,owner,user,"personal-revoked","revoked",False)
    node_state(sql,owner,user)
    def current():
        data=page()["data"]
        assert {n["node_id"] for n in data}=={"personal-a","personal-pending","personal-offline","personal-fenced","personal-revoked"}
        assert all(not n["ready"] for n in data if n["node_id"]!="personal-a")
        return data[0]
    def mutate(action,revision,expected=200,*,token=control,key=None,node="personal-a",version="1",extra=None):
        body=dict(action=action,expected_revision=str(revision),node_version=version)
        if extra:body.update(extra)
        code,_,data=request(ctx,"PUT",BASE+"/"+node,dict(token,**{"Idempotency-Key":key or uid()}),body)
        assert code==expected,(action,code,expected)
        return json.loads(data)
    assert current()["ready"]
    assert page(interrupt)["scope"]=="supply:interrupt"
    assert all("interrupt_token" not in item for auth in (read,control,interrupt) for item in page(auth)["data"])
    forged=dict(interrupt_token="e"*64)
    for limited in (read,control):
        mutate("interrupt",0,403,token=limited,extra=forged)
    for action in ("pause","resume","drain"):
        mutate(action,0,403,token=interrupt)
    mutate("pause",0,422,extra=forged)
    mutate("interrupt",0,422,token=interrupt)
    for malformed in [None,0,"f"*63,"A"*64]:
        mutate("interrupt",0,422,token=interrupt,extra=dict(interrupt_token=malformed))
    mutate("interrupt",0,409,token=interrupt,extra=forged)
    mutate("interrupt",0,404,token=interrupt,extra=forged,node="hidden")
    mutate("interrupt",0,404,token=interrupt,extra=forged,node="wrong-environment")
    print("PASS purpose-bound interrupt approval, invalid and stale token refusal, no authority widening",flush=True)
    mutate("pause",0,403,token=read)
    mutate("pause",0,404,node="hidden")
    mutate("pause",0,404,node="wrong-environment")
    mutate("pause",0,422,extra=dict(owner=foreign))
    mutate("pause",0,409,version="2")
    assert sql("SELECT count(*) FROM personal_supply_changes")=="0"
    print("PASS role isolation, explicit OIDC read/control consent, personal ownership and environment binding",flush=True)
    key=uid()
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as executor:
        results=list(executor.map(lambda _:mutate("pause",0,key=key),range(2)))
    assert results[0]==results[1] and results[0]["revision"]=="1"
    mutate("drain",0,409,key=key)
    assert current()["mode"]=="paused" and not current()["ready"] and not current()["can_resume"]
    mutate("resume",1,409)
    offer=attempt(sql,owner,user)
    denied_dispatch(sql,offer)
    sql("UPDATE worker_sessions SET last_seen_at=clock_timestamp(),expires_at=clock_timestamp()+interval '45 seconds' WHERE node_id='personal-a'")
    assert current()["can_resume"] and not page(read)["data"][0]["can_resume"]
    mutate("resume",1)
    assert mutate("pause",0,key=key)==results[0] and current()["ready"]
    sql(offer)
    assert current()["occupancy"]=="offered" and not current()["ready"]
    mutate("pause",2)
    start="""UPDATE worker_execution_attempts SET state='started',ack_digest='fixture',execution_journal_id='journal',
      broker_grant_id='grant',broker_epoch=1,slot_generation=1,start_budget_ms=12000 WHERE node_id='personal-a';"""
    denied_dispatch(sql,start)
    sql("UPDATE worker_execution_attempts SET state='rejected' WHERE node_id='personal-a'; UPDATE worker_sessions SET last_seen_at=clock_timestamp() WHERE node_id='personal-a';")
    mutate("resume",3)
    sql(attempt(sql,owner,user))
    sql(start.replace("WHERE node_id='personal-a'", "WHERE node_id='personal-a' AND state='offered'"))
    assert current()["occupancy"]=="running"
    mutate("drain",4)
    assert current()["mode"]=="draining" and current()["occupancy"]=="running"
    sql("UPDATE worker_sessions SET last_seen_at=clock_timestamp() WHERE node_id='personal-a'")
    mutate("resume",5,409)
    sql("UPDATE worker_sessions SET connection_epoch=connection_epoch+1 WHERE node_id='personal-a'")
    assert current()["occupancy"]=="unknown" and not current()["can_resume"]
    sql("UPDATE worker_execution_attempts SET state='unknown' WHERE state='started'")
    mutate("resume",5,409)
    assert all("interrupt_token" not in item for item in page(interrupt)["data"])
    mutate("interrupt",5,409,token=interrupt,extra=forged)
    assert request(ctx,"DELETE",revoke_interrupt,interrupt)[0]==204
    mutate("interrupt",5,401,token=interrupt,extra=forged)
    assert current()["occupancy"]=="unknown" and sql("SELECT count(*) FROM personal_supply_changes")=="5"
    sql("UPDATE worker_sessions SET expires_at=clock_timestamp()-interval '1 second' WHERE node_id='personal-a'")
    assert current()["connection"]=="expired" and not current()["ready"]
    print("PASS concurrent idempotency, stale intent, fresh heartbeat, late start denial, busy drain and unknown occupancy",flush=True)
    for index in range(14):
        node_state(sql,owner,user,"z-"+str(index),state="offline",live=False)
    first=page()
    assert len(first["data"])==16 and first["next_cursor"]==first["data"][-1]["node_id"]
    last=page(suffix="?"+urlencode(dict(after=first["next_cursor"])))
    assert last["next_cursor"] is None and len(set(n["node_id"] for n in first["data"]+last["data"]))==19
    settings,revoke_settings=connect(ctx,fixture,"supply-settings")
    exercise_settings(ctx,sql,owner,user,settings,revoke_settings,(read,control),request,node_state,attempt)
    assert request(ctx,"DELETE",revoke_control,control)[0]==204
    assert request(ctx,"GET",BASE,control)[0]==401
    mutate("resume",5,401)
    assert page(read)["scope"]=="supply:read"
    assert request(ctx,"DELETE",revoke_read,read)[0]==204 and request(ctx,"GET",BASE,read)[0]==401
    assert sql("SELECT count(*) FROM job_settlements")=="0"
    print("PASS paginated metadata, independent revocation and zero settlements",flush=True)
    return user,owner


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--environment",type=Path,required=True)
    cli.add_argument("--server-binary",type=Path,required=True)
    cli.add_argument("--prior",type=Path,required=True)
    cli.add_argument("--prior-version",type=int,choices=(126,127,128,129),default=126)
    cli.add_argument("--desktop",type=Path,required=True)
    cli.add_argument("--bridge",type=Path)
    cli.add_argument("--ingress",type=Path,default=ROOT/"distribution/personal/job-ingress.py")
    a=cli.parse_args()
    cfg=a.environment/"identity/user-config.json"
    profile=json.loads(cfg.read_bytes())
    assert (profile["issuer"],profile["client_id"],profile["user_origin"],profile["environment"])==(H["ISSUER"],"orange-user",H["SITE"],"dev")
    fixture=cfg.with_name("fixture.json")
    with tempfile.TemporaryDirectory(prefix="orange-supply-") as tmp,database(a.environment/"database-url","orange_supply_") as (_,url):
        sql=H["database_client"](url)
        env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(cfg),ORANGE_USER_BIND="127.0.0.1:0")
        tls=Path(tmp)/"tls"
        subprocess.run([sys.executable,"-B",a.desktop/"scripts/prepare-personal-account-dev-tls.py","--output",tls],check=True)
        subprocess.run([a.prior,"--migrate-development"],env=env,check=True)
        history=f"SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<={a.prior_version} AND success ORDER BY version"
        old=sql(history)
        assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")==str(a.prior_version)
        with listening(a.server_binary,env,"User API") as api,runpy.run_path(str(a.ingress))["running"](tls,urlsplit(api).port):
            assert sql(history)==old and sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="130"
            ctx=ssl.create_default_context(cafile=str(tls/"ca.pem"))
            user,owner=exercise(ctx,fixture,sql)
            if a.bridge:
                sys.path.insert(0,str(a.desktop.resolve()/"scripts"))
                from supply_acceptance import qualify
                node_state(sql,owner,user,"desktop-device")
                offers(sql,"desktop-device","desktop-fixture")
                interrupt_fixture(sql,owner,user)
                qualify(sql,lambda url:H["login"](ctx,url,fixture),tls,a.bridge,user,owner)
                verify_interrupted_fixture(sql)


if __name__=="__main__":
    if not __debug__:raise SystemExit("Assertions required")
    main()
