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


def run(programs,private):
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
        with ExitStack() as stack:
            user=stack.enter_context(listening(programs/"orange-user-api",userenv,"User API"))
            admin=stack.enter_context(listening(programs/"orange-admin-api",adminenv,"Admin API"))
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
            try:
                sql(f'ALTER DATABASE "{name}" SET default_transaction_read_only=on',True)
                cut_connections()
                observe(503)
                sql(f'ALTER DATABASE "{name}" ALLOW_CONNECTIONS false',True)
                cut_connections()
                observe(503)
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
            print(json.dumps({"api_roles":2,"concurrent_healthy_samples":24,"read_only_ready":503,"disconnected_ready":503,"disconnected_live":204,
                    "unavailable_submission":503,"outage_jobs":0,"recovered_jobs":counts[0],"recovered_reserved_microcredits":counts[1],
                    "replay_added_ledger_transactions":0,"replay_added_events":0,"fixture_quote":True}),flush=True)


if __name__=="__main__":
    if not __debug__:raise SystemExit("Active assertions required")
    cli=argparse.ArgumentParser();cli.add_argument("--bin-directory",type=Path)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    args=cli.parse_args()
    with binaries(args.bin_directory) as programs:run(programs,args.environment.resolve(strict=True))
