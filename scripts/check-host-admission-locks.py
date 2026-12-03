#!/usr/bin/env python3.12
"""Exercise packaged User API admission against actual PostgreSQL locks and private synthetic Host rows."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack,contextmanager
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import selectors
import shutil
import subprocess
import tempfile
import time
from urllib.parse import unquote,urlsplit
from uuid import uuid4

from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
call=runpy.run_path(str(ROOT/"scripts/check-scoped-upload-admission.py"))["call"]
def uid():return str(uuid4())

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment",type=Path,default=ROOT/".local")
    parser.add_argument("--bin-directory",type=Path)
    args=parser.parse_args();private=args.environment.resolve(strict=True)
    with ExitStack() as stack:
        programs=stack.enter_context(binaries(args.bin_directory))
        _,url=stack.enter_context(database(private/"database-url","orange_host_lock_"))
        storage=stack.enter_context(tempfile.TemporaryDirectory())
        db=urlsplit(url);pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),
            PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]),PGCONNECT_TIMEOUT="5")
        psql=[shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-X","-w","-Atq","-v","ON_ERROR_STOP=1"]
        def sql(query):
            return subprocess.check_output(psql,env=pg,input=query,text=True,timeout=8).strip()
        config=private/"identity/user-config.json";origin=json.loads(config.read_bytes())["user_origin"]
        api=stack.enter_context(listening(programs/"orange-user-api",dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",
            ORANGE_USER_BIND="127.0.0.1:0",ORANGE_USER_CONFIG_FILE=str(config),ORANGE_ARTIFACT_ROOT=storage),"User API"))
        def make_user():
            u,root,session=uid(),uid(),uid();token,csrf=secrets.token_hex(32),secrets.token_hex(32)
            sql(f"""INSERT INTO owners(owner_id) VALUES('{u}');INSERT INTO users(user_id,issuer,subject,personal_owner_id)
                VALUES('{u}','host-lock-development','{u}','{u}');INSERT INTO wallets(owner_id,gift) VALUES('{u}',100);
                INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{root}','{u}','{root}',100);
                INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{session}','{u}','{csrf}',t,t+900,t+1800 FROM (SELECT extract(epoch FROM now())::bigint t) clk""")
            key=uid();headers={"Cookie":"__Host-orange-user="+token,"Origin":origin,"X-CSRF-Token":csrf,"Idempotency-Key":key,"Content-Type":"application/json"}
            route=f"/api/v1/owners/{u}/uploads";body=b"private fixture"
            status,_,doc=call(api,"POST",route,headers,dict(upload_id=key,size_bytes=str(len(body)),sha256=hashlib.sha256(body).hexdigest(),media_type="text/plain"))
            assert status==200,(status,doc.get("code"))
            status,_,doc=call(api,"PUT",route+"/"+key+"/content",{**headers,"Content-Type":"text/plain"},body)
            assert status==200 and doc["state"]=="available",(status,doc.get("code"))
            return u,headers,dict(root_budget_id=root,input_artifact_id=doc["artifact_id"],input_version_id=doc["version_id"],
                                  resource_profile_id="dev-gvisor-linux-arm64-v1",workspace_ttl_seconds=300)
        alice,bob,charlie=[make_user() for _ in range(3)]
        def issue(actor,key):
            _,headers,payload=actor
            status,meta,body=call(api,"POST","/api/v1/agent/runs",{**headers,"Idempotency-Key":key},payload)
            assert meta["cache-control"]=="no-store"
            return status,body
        def reject(result):
            status,doc=result;assert status==503 and doc["code"]=="HOST_POOL_UNAVAILABLE",(status,doc.get("code"))
        def host(id):
            sql(f"""INSERT INTO cloud_pool_hosts(host_instance_id,certificate_sha256,profile_id,attestation_digest,region_id,max_workspaces,
                live_until,accepting,credential_expires_at,input_protocol_version)
                VALUES('{id}','{hashlib.sha256(id.encode()).hexdigest()}','dev-gvisor-linux-arm64-v1','{'e'*64}','dev-local',1,now()+interval '5 minutes',true,now()+interval '1 hour',1)""")
        @contextmanager
        def hold(id,assignment):
            with subprocess.Popen(psql,env=pg,stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True,bufsize=1) as conn:
                try:
                    conn.stdin.write(f"BEGIN;UPDATE cloud_pool_hosts SET {assignment} WHERE host_instance_id='{id}' RETURNING pg_backend_pid();\n");conn.stdin.flush()
                    with selectors.DefaultSelector() as ready:
                        ready.register(conn.stdout,selectors.EVENT_READ)
                        if not ready.select(8):raise TimeoutError("Private Host row lock not acquired")
                        pid=int(conn.stdout.readline().strip())
                    def release():
                        conn.stdin.write("COMMIT;\n");conn.stdin.flush()
                    yield pid,release
                finally:
                    conn.stdin.close()
                    conn.wait(timeout=8)
        def wait_for_host(future,pid):
            deadline=time.monotonic()+4
            while not future.done() and time.monotonic()<deadline:
                if sql(f"SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND {pid}=ANY(pg_blocking_pids(pid)))")=="t":return
                time.sleep(.01)
            raise AssertionError("No actual wait on the owned heartbeat transaction")
        host("a-host");host("b-host")
        with ThreadPoolExecutor(max_workers=2) as workers:
            with hold("a-host","accepting=accepting") as (pid,release):
                code,other=issue(charlie,uid());assert code==201 and sql(f"SELECT host_instance_id FROM cloud_workspaces WHERE run_id='{other['run_id']}'")=="b-host"
                reject(issue(alice,uid()))
                assert sql(f"SELECT count(*) FROM cloud_runs WHERE owner_id='{alice[0]}'")=="0"
                key=uid();pending=workers.submit(issue,alice,key);wait_for_host(pending,pid);release();code,original=pending.result(timeout=8)
                assert code==201 and sql(f"SELECT host_instance_id FROM cloud_workspaces WHERE run_id='{original['run_id']}'")=="a-host"
                assert issue(alice,key)==(201,original)
            host("c-host")
            with hold("c-host","accepting=false") as (pid,release):
                pending=workers.submit(issue,bob,uid());wait_for_host(pending,pid);release();reject(pending.result(timeout=8))
        assert sql("SELECT count(*) FROM cloud_runs")=="2" and sql("SELECT count(*) FROM cloud_workspaces")=="2"
        assert sql("SELECT count(*) FROM jobs")=="0" and sql("SELECT count(*) FROM ledger_transactions")=="0"
    print(json.dumps(dict(unlocked_alternative=True,bounded_refusal=True,blocked_heartbeat_observed=True,
                          lost_acceptance_denied=True,committed_runs=2,replay_extra_workspaces=0,ledger_entries=0)),flush=True)
if __name__=="__main__":main()
