#!/usr/bin/env python3.12
"""Validate cross-process transfer limits, live migration and original actor attribution on three owned HTTP servers."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
from http.client import HTTPConnection
import json
import os
import runpy
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
from urllib.parse import unquote,urlsplit
import uuid
import secrets

from acceptance_origins import reserve_origins
from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries,unpack_archive

ROOT=Path(__file__).resolve().parents[1]
def uid():return str(uuid.uuid4())

def connection(origin):
    host=urlsplit(origin)
    assert host.scheme=="http" and host.hostname=="127.0.0.1" and host.port
    return HTTPConnection(host.hostname,host.port,timeout=15)

def response(c):
    r=c.getresponse()
    return r.status,dict((k.lower(),v) for k,v in r.getheaders()),json.loads(r.read(65537))

def call(origin,method,path,h,data=None):
    c=connection(origin)
    try:
        body=data if isinstance(data,bytes) else json.dumps(data).encode() if data is not None else None
        c.request(method,path,body,h)
        return response(c)
    finally:c.close()

def start_put(item):
    origin,path,h,payload,_,_=item;c=connection(origin)
    c.putrequest("PUT",path)
    for k,v in {**h,"Content-Length":str(len(payload))}.items():c.putheader(k,v)
    c.endheaders(payload[:1]);return c

def denied(r):
    code,h,body=r
    assert code==429 and body["code"]=="UPLOAD_ADMISSION_LIMIT" and body["retry_class"]=="backoff",(code,body)
    assert h["cache-control"]=="no-store" and h["retry-after"]=="5" and h["x-orange-retry-class"]=="backoff"

def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path)
    prior=cli.add_mutually_exclusive_group(required=True)
    prior.add_argument("--prior",type=Path);prior.add_argument("--prior-bin-directory",type=Path)
    cli.add_argument("--prior-sha256")
    cli.add_argument("--web-repo",type=Path)
    cli.add_argument("--static-site",type=Path)
    cli.add_argument("--intent-rate",action="store_true",help="Exercise the cumulative user and payer rate of new upload intents")
    args=cli.parse_args()
    if args.static_site and not args.web_repo:cli.error("--static-site requires --web-repo")
    if args.web_repo:
        web=args.web_repo.resolve(strict=True);node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
        reserve_origins(43122)
        subprocess.run([os.sys.executable,web/"scripts/local-tls.py"],cwd=web,check=True)
        site=(args.static_site or web/"apps/web/dist").resolve(strict=True)
        for filename,source in [("artifacts.schema.json","contracts/json-schema/artifacts.schema.json"),("artifacts.openapi.json","contracts/openapi/artifacts.v1.json")]:
            assert (web/"docs/contracts"/filename).read_bytes()==(ROOT/source).read_bytes()
    if bool(args.prior)!=bool(args.prior_sha256):cli.error("Original archive SHA-256 required")
    private=args.environment.resolve(strict=True);cfg=private/"identity/user-config.json";origin=json.loads(cfg.read_bytes())["user_origin"]
    with ExitStack() as resources:
        old=resources.enter_context(unpack_archive(args.prior.resolve(strict=True),args.prior_sha256))/"bin" if args.prior else args.prior_bin_directory.resolve(strict=True)
        current=resources.enter_context(binaries(args.bin_directory))
        _,url=resources.enter_context(database(private/"database-url","orange_scoped_upload_"));db=urlsplit(url)
        pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]),PGCONNECT_TIMEOUT="5")
        def sql(q):
            return subprocess.check_output([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-X","-w","-Atq","-v","ON_ERROR_STOP=1"],
                input=q,text=True,env=pg,timeout=10).strip()
        scratch=Path(resources.enter_context(tempfile.TemporaryDirectory()))
        edge=scratch/"edge.json";edge.write_text(json.dumps(dict(body_idle_seconds=120,body_total_seconds=180)))
        def server(bin_dir):
            store=resources.enter_context(tempfile.TemporaryDirectory())
            env=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_USER_CONFIG_FILE=str(cfg),
                     ORANGE_USER_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=store,ORANGE_HTTP_EDGE_FILE=str(edge))
            return resources.enter_context(listening(bin_dir/"orange-user-api",env,"User API"))
        historic=server(old);assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="96"
        team,a,b,c=[uid() for _ in range(4)];sessions={}
        sql(f"INSERT INTO owners(owner_id) VALUES('{team}');INSERT INTO organizations(organization_id,name) VALUES('{team}','Scoped upload fixture');")
        def create_user(u,org):
            token,csrf=secrets.token_hex(32),secrets.token_hex(32)
            sql(f"""INSERT INTO owners(owner_id) VALUES('{u}');INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{u}','upload-fixture','{u}','{u}');
                INSERT INTO memberships(organization_id,user_id,role) VALUES('{org}','{u}','member');
                INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{uid()}','{u}','{csrf}',t,t+900,t+1800 FROM (SELECT EXTRACT(epoch FROM now())::bigint t) clk;""")
            sessions[u]={"Cookie":"__Host-orange-user="+token,"X-CSRF-Token":csrf,"Origin":origin,"Content-Type":"application/json"}
        for u in (a,b,c):create_user(u,team)
        def new(origin,user,owner):
            key=uid();data=json.dumps({"synthetic":key}).encode();path=f"/api/v1/owners/{owner}/uploads";h={**sessions[user],"Idempotency-Key":key}
            code,_,v=call(origin,"POST",path,h,dict(upload_id=key,sha256=hashlib.sha256(data).hexdigest(),size_bytes=str(len(data)),media_type="application/json"))
            assert code==200 and v["state"]=="staging",(code,v)
            return origin,path+"/"+key+"/content",h,data,v["artifact_id"],v["version_id"]
        def wait_writing(ids):
            quoted=','.join("'"+u+"'" for u in ids);deadline=time.monotonic()+5
            while time.monotonic()<deadline:
                rows=sql(f"SELECT artifact_id FROM artifact_transfers WHERE artifact_id IN({quoted}) AND state='writing'").splitlines()
                if rows:
                    assert len(rows)==1,rows
                    return ids.index(rows[0])
                time.sleep(.025)
            raise TimeoutError("Owned upload did not reach writing state")
        def finish(conn,item):
            try:
                conn.send(item[3][1:]);code,_,v=response(conn)
                assert code==200 and v["version_id"]==item[5] and v["state"]=="available",(code,v)
            finally:conn.close()
        def upload(item):
            origin,path,h,data,_,_=item
            return call(origin,"PUT",path,h,data)
        def limit(kind,id,n):
            assert kind in ("owner","user","node") and isinstance(n,int) and 0<=n<=1024
            assert sql(f"UPDATE artifact_upload_limits SET limit_override={n} WHERE kind='{kind}' AND subject='{id}' RETURNING subject")==id
        base=sql("SELECT json_build_array((SELECT count(*) FROM jobs),(SELECT count(*) FROM ledger_transactions))")
        original=new(historic,a,team);old_conn=start_put(original);resources.callback(old_conn.close);wait_writing([original[4]])
        api1,api2=server(current),server(current)
        current_schema=max(int(m.name.split("_",1)[0]) for m in (ROOT.parent/"services/control-plane/migrations").glob("*.sql"))
        assert current_schema>=97 and sql("SELECT max(version) FROM _sqlx_migrations WHERE success")==str(current_schema)
        assert sql("SELECT count(*) FROM _sqlx_migrations WHERE success AND version=97")=="1"
        old_facts=sql(f"SELECT admission_owner FROM artifact_transfers WHERE artifact_id='{original[4]}' AND requesting_user IS NULL AND admission_node IS NULL AND state='writing'")
        assert old_facts==team
        limit('owner',team,1)
        waiting=new(api2,b,team);denied(upload(waiting))
        old_new=new(historic,a,team);code,_,_=upload(old_new);assert code==503,code
        assert sql(f"SELECT count(*) FROM artifact_transfers WHERE artifact_id='{old_new[4]}'")=="0"
        finish(old_conn,original);assert upload(waiting)[0]==200
        assert sql(f"SELECT requesting_user FROM artifact_transfers WHERE artifact_id='{waiting[4]}'")==b
        def race(items):
            # Each accepted socket holds only one tiny synthetic partial file.
            with ThreadPoolExecutor(max_workers=2) as pool:conns=list(pool.map(start_put,items))
            try:
                winner=wait_writing([i[4] for i in items]);loser=1-winner
                denied(response(conns[loser]));conns[loser].close()
                lost=items[loser]
                assert sql(f"SELECT count(*) FROM artifact_transfers WHERE artifact_id='{lost[4]}'")=="0"
                unrelated=new(api1,c,c);assert upload(unrelated)[0]==200
                finish(conns[winner],items[winner]);assert upload(lost)[0]==200
                for item in items:
                    assert sql(f"SELECT count(*) FROM artifact_transfers WHERE artifact_id='{item[4]}' AND state='attached'")=="1"
            finally:
                for conn in conns:conn.close()
        race([new(api1,a,team),new(api2,b,team)])
        limit('owner',team,12);limit('user',a,1)
        race([new(api1,a,a),new(api2,a,team)])
        delegated=new(api1,a,team);key=delegated[2]["Idempotency-Key"]
        # A different team member holds an explicit write ACL for this fixture artifact.
        sql(f"INSERT INTO resource_acl(resource_id,user_id,access) SELECT resource_id,'{b}','write' FROM artifacts WHERE artifact_id='{delegated[4]}'")
        delegate=(*delegated[:2],{**sessions[b],"Idempotency-Key":key},*delegated[3:])
        limit("user",b,0);denied(upload(delegate))
        limit("user",b,1);assert upload(delegate)[0]==200
        assert sql(f"SELECT requesting_user FROM artifact_transfers WHERE artifact_id='{delegated[4]}'")==b
        limit("user",b,0);assert upload(delegate)[0]==200
        assert sql(f"SELECT count(*) FROM artifact_transfers WHERE artifact_id='{delegated[4]}'")=="1"
        limit("user",a,1);limit("user",b,4);limit("owner",team,1)
        held=new(api1,a,team);conn=start_put(held);resources.callback(conn.close);wait_writing([held[4]])
        route=f"/api/v1/owners/{team}/upload-capacity"
        for u,n,cap in ((a,"1",1),(b,"0",4)):
            rc,meta,value=call(api1,"GET",route,sessions[u])
            assert rc==200 and meta["cache-control"]=="no-store" and value==dict(owner_id=team,user_id=u,user_held=n,user_limit=cap,owner_limit=1,owner_has_capacity=False)
        assert call(api1,"GET",route+"?user_id="+a,sessions[b])[0]==422 and call(api1,"GET",route,{})[0]==401
        if args.web_repo:
            assert origin=="https://127.0.0.1:43122"
            f=dict(api=api1,site=str(site),index_sha256=hashlib.sha256((site/"index.html").read_bytes()).hexdigest(),alice=a,bob=b,team=team,
                   a_cookie=sessions[a]["Cookie"],b_cookie=sessions[b]["Cookie"],signal=str(scratch/"observed"))
            if args.intent_rate:
                f.update(rate_user=c,rate_cookie=sessions[c]["Cookie"],user_csrf=sessions[c]["X-CSRF-Token"])
                sample,_=runpy.run_path(str(ROOT/"scripts/check-authorized-image-inspection.py"))["sample"]()
                png=scratch/"rate-input.png";png.write_bytes(sample);f["png"]=str(png);f["png_sha256"]=hashlib.sha256(sample).hexdigest()
            log=scratch/"browser.log"
            with log.open("w") as stream:
                browser=subprocess.Popen([node,web/"apps/web/scripts/real-upload-capacity.mjs"],cwd=web,stdin=subprocess.PIPE,stdout=stream,stderr=subprocess.STDOUT,text=True)
                try:
                    browser.stdin.write(json.dumps(f));browser.stdin.close()
                    deadline=time.monotonic()+70
                    while not (scratch/"observed").is_file():
                        if browser.poll() is not None:raise RuntimeError("Browser exited before capacity observation: "+log.read_text()[-1600:])
                        if time.monotonic()>deadline:raise TimeoutError("Browser capacity observation")
                        time.sleep(.08)
                    sql(f"UPDATE memberships SET role='viewer' WHERE organization_id='{team}' AND user_id='{b}'")
                    if browser.wait(timeout=35):raise RuntimeError("Browser failed: "+log.read_text()[-1600:])
                finally:
                    if browser.poll() is None:browser.kill();browser.wait()
            lines=log.read_text().splitlines()
            if args.intent_rate:
                ui,=[json.loads(line) for line in lines if line.startswith('{"upload_rate_ui"')]
                assert ui["upload_rate_ui"]==dict(index=f["index_sha256"],refused=429,wait_seconds=5,retried_original=True,png_verified=True)
                print(json.dumps(ui),flush=True)
            marker=json.loads(lines[-1])
            assert marker==dict(upload_index=f["index_sha256"],own_count=True,other_counts_hidden=True,revoked_hidden=True)
            print(json.dumps(marker),flush=True)
        else:
            sql(f"UPDATE memberships SET role='viewer' WHERE organization_id='{team}' AND user_id='{b}'")
        assert call(api1,"GET",route,sessions[b])[0]==403
        finish(conn,held)
        if args.intent_rate:
            from upload_intent_rate_acceptance import verify_intents
            verify_intents([api1,api2],historic,sql,call,sessions,create_user)
        assert sql("SELECT json_build_array((SELECT count(*) FROM jobs),(SELECT count(*) FROM ledger_transactions))")==base
    print(json.dumps(dict(historical_schema=96,upload_schema=97,unknown_historic_actor_preserved=True,old_writer_fenced=True,
                          owner_winners=1,user_winners=1,unrelated_completed=True,delegate_accounted=True,replay_new_transfers=0,financial_facts_unchanged=True,scope_revocation=True,browser=bool(args.web_repo))))

if __name__=="__main__":main()
