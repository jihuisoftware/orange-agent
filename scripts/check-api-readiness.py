#!/usr/bin/env python3.12
"""Isolate one temporary database and observe the real API listeners and job/ledger state throughout."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import tempfile
import time
from urllib.parse import unquote, urlsplit
import uuid

from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]


def request(origin, path, method="GET", headers=None, payload=None):
    target=urlsplit(origin)
    client=HTTPConnection(target.hostname,target.port,timeout=40)
    try:
        client.request(method,path,headers=headers or {},body=None if payload is None else json.dumps(payload))
        reply=client.getresponse()
        return reply.status,dict((k.lower(),v) for k,v in reply.getheaders()),reply.read(65537)
    finally:client.close()


def probe(origin,path,expected):
    start=time.monotonic()
    status,headers,body=request(origin,path)
    assert time.monotonic()-start<4
    assert status==expected and not body and headers["cache-control"]=="no-store",(path,status)
    if expected==503:assert headers["retry-after"]=="1"


def run(programs,private,operations=False,dashboard_web=None,alert_program=None,monitoring=None):
    with tempfile.TemporaryDirectory() as tmp,database(private/"database-url","orange_probe_") as (name,url):
        assert re.fullmatch(r"orange_probe_[0-9a-f]{32}",name)
        db=urlsplit(url)
        env=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),
                 PGPASSWORD=unquote(db.password or ""),PGCONNECT_TIMEOUT="5")
        psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        def sql(query,admin=False):
            return subprocess.check_output([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],input=query,
                    env=dict(env,PGDATABASE="postgres" if admin else name),text=True,timeout=12).strip()
        def cut_connections():
            sql(f"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='{name}'",True)
        common={"PATH":os.defpath,"DATABASE_URL":url,"ORANGE_ENV":"development"}
        ucfg=private/"identity/user-config.json";site=json.loads(ucfg.read_bytes())["user_origin"]
        userenv=dict(common,ORANGE_USER_CONFIG_FILE=str(ucfg),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=tmp)
        adminenv=dict(common,ORANGE_ADMIN_CONFIG_FILE=str(private/"identity/admin-config.json"),ORANGE_ADMIN_BIND="127.0.0.1:0")
        if operations:
            from operations_scrape import address,values,verify_dashboard
            ua=address();aa=address()
            while ua==aa:aa=address()
            userenv["ORANGE_METRICS_BIND"]=ua
            adminenv["ORANGE_METRICS_BIND"]=aa
            observer="http://"+aa
        with ExitStack() as stack:
            user=stack.enter_context(listening(programs/"orange-user-api",userenv,"User API"))
            admin=stack.enter_context(listening(programs/"orange-admin-api",adminenv,"Admin API"))
            if operations:
                for wrong in (user,admin,"http://"+ua):
                    assert request(wrong,"/metrics/operations")[0]==404
                    if dashboard_web:assert request(wrong,"/operations")[0]==404
                empty=values(request,observer)
                if dashboard_web:verify_dashboard(request,observer,dashboard_web,empty)
                assert not any(empty.values()) and not any(k.startswith("oldest_") for k in empty)
            def observe(ready):
                for origin in (user,admin):
                    probe(origin,"/livez",204)
                    probe(origin,"/readyz",ready)
            observe(204)
            with ThreadPoolExecutor(max_workers=12) as clients:
                list(clients.map(lambda _:probe(user,"/readyz",204),range(24)))
            owner,root,quote,invocation,session_id,key=(str(uuid.uuid4()) for _ in range(6))
            token,csrf=secrets.token_hex(32),secrets.token_hex(32)
            digest="a"*64
            sql(f"""BEGIN;
                INSERT INTO owners(owner_id) VALUES('{owner}');
                INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{owner}','fixture','{owner}','{owner}');
                INSERT INTO wallets(owner_id,gift) VALUES('{owner}',100);
                INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{root}','{owner}','fixture',100);
                INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                VALUES('{quote}','{owner}','{root}','{invocation}','{digest}','development-readiness-v1',7,clock_timestamp()+interval '5 minutes');
                INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{session_id}','{owner}','{csrf}',t,t+600,t+1200
                FROM (SELECT extract(epoch FROM now())::bigint t) clock;
                COMMIT;""")
            headers={"Cookie":"__Host-orange-user="+token,"X-CSRF-Token":csrf,"Origin":site,"Content-Type":"application/json","Idempotency-Key":key}
            payload={"root_budget_id":root,"invocation_id":invocation,"purpose":"primary","quote_id":quote,"request_projection_digest":digest}
            def submit():return request(user,"/api/v1/owners/"+owner+"/jobs","POST",headers,payload)
            def effects():
                return sql(f"SELECT (SELECT count(*) FROM jobs WHERE owner_id='{owner}'),(SELECT reserved FROM budget_roots WHERE root_budget_id='{root}'),"
                           f"(SELECT count(*) FROM ledger_transactions WHERE owner_id='{owner}'),(SELECT count(*) FROM outbox WHERE owner_id='{owner}')")
            before=effects()
            assert before=="0|0|0|0" and request(user,"/api/v1/session",headers=headers)[0]==200
            if operations:
                private_marker="redaction-"+str(uuid.uuid4())
                sql(f"""BEGIN;
                    INSERT INTO reconciliation_cases(case_id,owner_id,environment,business_ref,state,next_check_at)
                    VALUES ('{private_marker}','{owner}','dev','{private_marker}','investigating',1),
                           ('external-{private_marker}','{owner}','staging','{private_marker}','open',1);
                    INSERT INTO test_stripe_inbox(merchant_id,event_id,kind,session_id,raw_sha256)
                    VALUES ('{private_marker}','due','fixture','{session_id}','{digest}'),('{private_marker}','later','fixture','{session_id}','{digest}');
                    INSERT INTO test_stripe_work(merchant_id,event_id,next_attempt)
                    VALUES ('{private_marker}','due',clock_timestamp()),('{private_marker}','later',clock_timestamp()+interval '1 hour');
                    COMMIT;""")
                first_read=values(request,observer,(owner,root,session_id,private_marker))
                assert first_read["due_checkout_events"]==first_read["unresolved_cases"]==1
            try:
                sql(f'ALTER DATABASE "{name}" SET default_transaction_read_only=on',True)
                cut_connections()
                observe(503)
                sql(f'ALTER DATABASE "{name}" ALLOW_CONNECTIONS false',True)
                cut_connections()
                observe(503)
                if operations:
                    status,h,body=request(observer,"/metrics/operations")
                    assert status==503 and not body and h["retry-after"]=="1"
                    if dashboard_web:probe(observer,"/operations",503)
                assert submit()[0]==503,"Unavailable database acknowledged job submission"
            finally:
                sql(f'ALTER DATABASE "{name}" ALLOW_CONNECTIONS true',True)
                sql(f'ALTER DATABASE "{name}" RESET default_transaction_read_only',True)
                cut_connections()
            assert effects()==before,"Outage changed reservations or ledger"
            observed=False
            for _ in range(10):
                if all(request(o,"/readyz")[0]==204 for o in (user,admin)):
                    observed=True;break
                time.sleep(.3)
            assert observed
            observe(204)
            status,_,first=submit()
            assert status==200, (status,first[:160])
            saved=effects()
            counts=list(map(int,saved.split('|')))
            assert counts[:2]==[1,7] and all(x>0 for x in counts[2:]),counts
            status,_,second=submit()
            assert status==200 and json.loads(second)["job_id"]==json.loads(first)["job_id"] and effects()==saved
            if operations:
                after=values(request,observer,(owner,root,session_id,private_marker,json.loads(first)["job_id"]))
                assert after["queued_jobs"]==after["pending_holds"]==1 and after["oldest_hold_seconds"]>=0
                assert after["outbox_pending"]>=1 and after["oldest_outbox_seconds"]>=0
                job=json.loads(first)["job_id"]
                node,attempt=(str(uuid.uuid4()) for _ in range(2))
                # Distinct fixture states exercise the gauge boundaries without starting a model.
                sql(f"""BEGIN;
                    INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES ('{node}','{owner}','dev','test','offline');
                    INSERT INTO worker_execution_attempts(attempt_id,job_id,command_id,node_id,session_id,connection_epoch,policy_generation,
                        lease_id,lease_expires_at,ack_deadline,payload_digest,assignment,state)
                    VALUES ('{attempt}','{job}','{uuid.uuid4()}','{node}','{session_id}',1,1,'{uuid.uuid4()}',now()+interval '1 hour',now()-interval '2 minutes',
                       '{digest}',decode('00','hex'),'offered'); COMMIT;""")
                private_values=(job,node,attempt,owner,private_marker)
                assert values(request,observer,private_values)["expired_attempts"]==0
                sql(f"UPDATE worker_execution_attempts SET lease_expires_at=now()-interval '1 minute' WHERE attempt_id='{attempt}'")
                assert values(request,observer,private_values)["expired_attempts"]==1
                sql(f"UPDATE worker_execution_attempts SET state='unknown' WHERE attempt_id='{attempt}'")
                unknown=values(request,observer,private_values)
                assert unknown["expired_attempts"]==0 and unknown["unknown_attempts"]==1
                if dashboard_web:verify_dashboard(request,observer,dashboard_web,unknown,private_values)
                if alert_program:
                    from operations_alert_drill import drill
                    def set_available(available):
                        sql(f'ALTER DATABASE "{name}" ALLOW_CONNECTIONS '+("true" if available else "false"),True)
                        if not available:cut_connections()
                    def clear_fixtures():
                        sql(f"""BEGIN;
                            UPDATE reconciliation_cases SET state='resolved' WHERE case_id='{private_marker}';
                            UPDATE test_stripe_work SET result='irrelevant' WHERE merchant_id='{private_marker}' AND event_id='due';
                            UPDATE worker_execution_attempts SET state='rejected' WHERE attempt_id='{attempt}' AND state='unknown';
                            COMMIT;""")
                    drill(alert_program,monitoring,request,observer,set_available,clear_fixtures,private_values)
                print(json.dumps({"operations_scrape":"verified","samples":len(after),"due_checkout":1,"unresolved_cases":1,
                      "positive_holds":1,"queued_jobs":1,"unavailable_scrape":503,"expired_lease_fixture":1,"unknown_attempt_fixture":1,"content_labels":0}),flush=True)
            print(json.dumps({"api_roles":2,"concurrent_healthy_samples":24,"read_only_ready":503,"disconnected_ready":503,"disconnected_live":204,
                    "unavailable_submission":503,"outage_jobs":0,"recovered_jobs":counts[0],"recovered_reserved_microcredits":counts[1],
                    "replay_added_ledger_transactions":0,"replay_added_events":0,"fixture_quote":True}),flush=True)


if __name__=="__main__":
    if not __debug__:raise SystemExit("Active assertions required")
    cli=argparse.ArgumentParser();cli.add_argument("--bin-directory",type=Path)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--operations",action="store_true")
    cli.add_argument("--dashboard-web",type=Path,help="Test the private dashboard in Chrome using the specified Web checkout")
    cli.add_argument("--prometheus",type=Path,help="Fixed local test binary extracted by check-operations-alerts.py")
    cli.add_argument("--monitoring",type=Path)
    args=cli.parse_args()
    if bool(args.prometheus)!=bool(args.monitoring) or (args.prometheus and not args.operations):cli.error("Alert drill requires an evaluator, rules and --operations")
    if args.dashboard_web and not args.operations:cli.error("--dashboard-web requires --operations")
    with binaries(args.bin_directory) as programs:run(programs,args.environment.resolve(strict=True),args.operations,args.dashboard_web.resolve(strict=True) if args.dashboard_web else None,
        args.prometheus.resolve(strict=True) if args.prometheus else None,args.monitoring.resolve(strict=True) if args.monitoring else None)
