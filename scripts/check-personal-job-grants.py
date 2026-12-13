#!/usr/bin/env python3
"""Private API, PostgreSQL and optional external desktop acceptance. No paid requests."""
import argparse
import concurrent.futures
import time
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import tempfile
import uuid
from urllib.parse import urlsplit,unquote

from owned_postgres import database
from platform_package_smoke import listening

ROOT=Path(__file__).resolve().parents[1]
GRANTS="/api/v1/account/job-recovery-grants/"
READ="/api/v1/automation/job-recovery"


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def fresh():
    return str(uuid.uuid4())


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--server-binary",type=Path,required=True)
    cli.add_argument("--desktop",type=Path)
    cli.add_argument("--desktop-target",type=Path,help="Explicit desktop debug target for a private probe build")
    cli.add_argument("--bridge",type=Path,help="Verified desktop release framework to load in Flutter")
    cli.add_argument("--previous-api",type=Path,help="Verified schema 114 executable for an isolated upgrade rehearsal")
    args=cli.parse_args()
    assert __debug__
    config=args.environment.resolve()/"identity/user-config.json"
    site=json.loads(config.read_bytes())["user_origin"]
    if site!="https://127.0.0.1:43122":raise ValueError("Expected development identity")
    with database(args.environment/"database-url","orange_job_grant_") as (_,url):
        db=urlsplit(url)
        penv=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port),PGUSER=unquote(db.username),
                  PGPASSWORD=unquote(db.password or ""),PGDATABASE=db.path[1:])
        def sql(query):
            return subprocess.run([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-X","-w","-qAt",
                "-v","ON_ERROR_STOP=1"],input=query,text=True,env=penv,stdout=subprocess.PIPE,check=True).stdout.strip()
        env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(config),
                 ORANGE_USER_BIND="127.0.0.1:0")
        inventory="SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=114 AND success ORDER BY version"
        before=None
        if args.previous_api:
            subprocess.run([args.previous_api.resolve(strict=True),"--migrate-development"],env=env,timeout=90,check=True)
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="114"
            before=sql(inventory)
            sid,legacy,owner=[fresh() for _ in range(3)]
            sql(f"""INSERT INTO owners(owner_id) VALUES('{owner}');
              INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{legacy}','upgrade-fixture','{legacy}','{owner}');
              INSERT INTO wallets(owner_id,gift) VALUES('{owner}',317);
              INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{digest(secrets.token_hex(32))}','{sid}','{legacy}','{secrets.token_hex(32)}',n,n+900,n+3600
                FROM (SELECT floor(extract(epoch FROM now()))::bigint n)t;""")
        with listening(args.server_binary.resolve(strict=True),env,"User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="130"
            assert sql("SELECT count(*) FROM _sqlx_migrations WHERE success AND version<=115")=="115"
            if before is not None:
                assert sql(inventory)==before
                assert sql(f"SELECT gift FROM wallets WHERE owner_id='{owner}'")=="317"
                assert sql(f"SELECT count(*) FROM user_sessions WHERE session_id='{sid}' AND NOT revoked")=="1"
                assert sql("SELECT count(*) FROM personal_job_grants")=="0"
                print("PASS 114 to personal 115, 126, 127, 128, 129 and 130, historical checksums, wallet and login preserved, no implicit job grant",flush=True)
            address=urlsplit(api)
            def request(path,status,headers,method="GET",body=None):
                connection=http.client.HTTPConnection(address.hostname,address.port,timeout=12)
                try:
                    connection.request(method,path,None if body is None else json.dumps(body),headers)
                    r=connection.getresponse()
                    data=r.read(65537)
                    if r.status!=status:raise AssertionError((method,path,r.status,status))
                    assert r.getheader("Cache-Control")=="no-store"
                    if status>=400:
                        assert b'"job_id"' not in data and b'"charge"' not in data and not r.getheader("x-orange-job-version")
                    if status==200 and "/jobs/" in path:
                        assert int(r.getheader("x-orange-job-version"))>0
                    return json.loads(data) if data and r.getheader("Content-Type","").startswith("application/json") else None
                finally:connection.close()
            def principal():
                user,owner,sid,job,budget,quote,invocation=[fresh() for _ in range(7)]
                cookie,csrf=secrets.token_hex(32),secrets.token_hex(32)
                sql(f"""BEGIN;
                  INSERT INTO owners(owner_id) VALUES('{owner}');
                  INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{user}','private-fixture','{user}','{owner}');
                  INSERT INTO wallets(owner_id,gift) VALUES('{owner}',500);
                  INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                    SELECT '{digest(cookie)}','{sid}','{user}','{csrf}',n,n+900,n+3600 FROM (SELECT floor(extract(epoch FROM now()))::bigint n)t;
                  INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{budget}','{owner}','private',500);
                  INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                    VALUES('{quote}','{owner}','{budget}','{invocation}','{'a'*64}','recovery-fixture',0,now()+interval '5 minutes');
                  INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased,submitting_user_id)
                    VALUES('{job}','{owner}','{budget}','{invocation}','primary','{quote}','{'b'*64}','queued',0,0,0,0,'{user}');
                  COMMIT;""")
                return dict(user=user,owner=owner,sid=sid,job=job,headers={"Cookie":"__Host-orange-user="+cookie,
                    "Origin":site,"X-CSRF-Token":csrf,"Content-Type":"application/json"})
            a,b=principal(),principal()
            def issue(actor):
                with tempfile.TemporaryDirectory() as folder:
                    file=Path(folder)/"personal.json"
                    tool=[sys.executable,"-I",ROOT/"distribution/platform/personal-key.py"]
                    outcome=subprocess.check_output([*tool,"prepare",file,"--scope","jobs:read","--label","Local recovery","--ttl-seconds","600"])
                    credential=json.loads(file.read_bytes())["credential"]
                    assert credential.encode() not in outcome and file.stat().st_mode & 0o077==0
                    assert subprocess.check_output([*tool,"request",file])==outcome
                    request_data=json.loads(outcome)
                    removal=json.loads(subprocess.check_output([*tool,"withdraw",file]))
                    assert request_data["method"]=="PUT" and removal["method"]=="DELETE" and removal["path"]==request_data["path"]
                    grant=credential.split(".")[1]
                    headers={**actor["headers"],**request_data["headers"]}
                    intent=request_data["body"]
                    path=request_data["path"]
                    assert path==GRANTS+grant and intent["verifier"]==digest(credential)
                    assert set(intent)=={"verifier","scope","audience"}
                    for extra in (["--ttl-seconds","601"],["--ttl-seconds","600","--replaces",fresh()]):
                        rejected=subprocess.run([*tool,"prepare",Path(folder)/"bad.json","--scope","jobs:read","--label","reject",*extra],capture_output=True)
                        assert rejected.returncode and not rejected.stdout and not (Path(folder)/"bad.json").exists()
                request(path,403,{k:v for k,v in headers.items() if k!="X-CSRF-Token"},"PUT",intent)
                request(path,422,headers,"PUT",dict(intent,scope="wallet:read"))
                request(path,422,headers,"PUT",dict(intent,owner_id=b["owner"]))
                registered=request(path,200,headers,"PUT",intent)
                assert registered==request(path,200,headers,"PUT",intent) and registered["grant_id"]==grant
                assert registered["owner_id"]==actor["owner"] and "verifier" not in registered
                request(path,409,headers,"PUT",dict(intent,verifier="e"*64))
                stored=sql(f"SELECT verifier FROM personal_job_grants WHERE grant_id='{grant}'")
                assert stored==digest(credential)
                def revoke():
                    request(path,204,headers,"DELETE")
                    request(path,204,headers,"DELETE")
                    request(path,409,headers,"PUT",intent)
                return credential,revoke
            def auth(token):return {"Authorization":"Bearer "+token}
            def status(actor):return READ+"/owners/"+actor["owner"]+"/jobs/"+actor["job"]
            cancelled=fresh()
            before=dict(a["headers"],**{"Idempotency-Key":cancelled})
            request(GRANTS+cancelled,204,before,"DELETE")
            request(GRANTS+cancelled,409,before,"PUT",dict(scope="jobs:read",
                 audience="orange-personal-job-recovery-v1",verifier=digest(secrets.token_hex(32))))
            assert sql(f"SELECT revoked AND verifier IS NULL FROM personal_job_grants WHERE grant_id='{cancelled}'")=="t"
            key,revoke=issue(a)
            other,_=issue(b)
            assert request(READ,200,auth(key))=={"scope":"jobs:read","user_id":a["user"],"owner_id":a["owner"]}
            assert request(status(a),200,auth(key))["job_id"]==a["job"]
            request(READ,401,auth("oa1."+key[4:]))
            request(READ,401,auth("oe1."+key[4:]))
            request(READ,401,dict(auth(key),Cookie=a["headers"]["Cookie"]))
            request(READ+"?account=other",422,auth(key))
            request(status(b),403,auth(key))
            request(READ+"/owners/"+a["owner"]+"/jobs/"+b["job"],404,auth(key))
            request("/api/v1/automation/account/wallet",401,auth(key))
            request("/api/v1/automation/account/earnings",401,auth(key))
            request(status(a),405,auth(key),"POST")
            if args.desktop:
                sys.path.insert(0,str(args.desktop.resolve()/"scripts"))
                from personal_job_acceptance import qualify
                qualify(api,a["job"],key,other,revoke,sql,target=args.desktop_target,bridge=args.bridge)
            else:
                revoke()
            request(status(a),401,auth(key))
            key,_=issue(a)
            sql(f"UPDATE user_sessions SET revoked=true WHERE session_id='{a['sid']}'")
            request(READ,401,auth(key))
            sql(f"UPDATE users SET active=false WHERE user_id='{b['user']}';UPDATE users SET active=true WHERE user_id='{b['user']}'")
            request(status(b),401,auth(other))
            expiring=principal()
            short,_=issue(expiring)
            # Delay an otherwise authorized read on its Job row until the
            # session expires. Observe the database lock, not just wall time.
            psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
            with subprocess.Popen([psql,"-X","-w","-qAt","-v","ON_ERROR_STOP=1"],env=penv,
                                  stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as holder:
                try:
                    holder.stdin.write(f"BEGIN; SELECT job_id FROM jobs WHERE job_id='{expiring['job']}' FOR UPDATE;\n")
                    holder.stdin.flush()
                    assert holder.stdout.readline().strip()==expiring["job"]
                    sql(f"UPDATE user_sessions SET idle_expires_at=floor(extract(epoch FROM now()))::bigint+4 WHERE session_id='{expiring['sid']}'")
                    with concurrent.futures.ThreadPoolExecutor(max_workers=1) as client:
                        pending=client.submit(request,status(expiring),401,auth(short))
                        deadline=time.monotonic()+8
                        observed=False
                        try:
                            while time.monotonic()<deadline:
                                if sql("SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE '%FROM jobs WHERE owner_id=%'")!="0":
                                    observed=True
                                if sql(f"SELECT idle_expires_at<=floor(extract(epoch FROM clock_timestamp())) FROM user_sessions WHERE session_id='{expiring['sid']}'")=="t":
                                    break
                                time.sleep(.08)
                        finally:
                            holder.stdin.write("ROLLBACK;\n")
                            holder.stdin.flush()
                        pending.result(timeout=10)
                        assert observed, "No Job row lock was observed"
                finally:
                    holder.stdin.close()
                    holder.wait(timeout=5)
            print("PASS session expiry while a real job read waited on PostgreSQL",flush=True)
            request(READ,401,auth(short))
            sql(f"UPDATE user_sessions SET revoked=true WHERE session_id='{expiring['sid']}'")
            assert sql("SELECT count(*) FROM jobs")=="3"
            assert sql("SELECT count(*) FROM job_settlements")=="0"
            assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
            print("PASS personal recovery grants, independent owner and submitter, CSRF, replay, logout, disable/reenable, no submission or settlement",flush=True)


if __name__=="__main__":
    if not __debug__:raise RuntimeError("Assertions required")
    main()
