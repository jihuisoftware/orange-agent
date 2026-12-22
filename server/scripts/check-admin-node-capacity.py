#!/usr/bin/env python3.12
"""Verify scoped capacity and atomic read audit using an actual Admin API and independently authenticated test Workers."""
import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import signal
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote,unquote,urlencode,urlsplit
import uuid

from acceptance_origins import reserve_origins
from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries, unpack_archive

ROOT=Path(__file__).resolve().parents[1]
request=runpy.run_path(str(ROOT/"scripts/check-api-readiness.py"))["request"]

def main(resources):
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path)
    cli.add_argument("--admin-repo",type=Path)
    cli.add_argument("--static-site",type=Path)
    cli.add_argument("--govern-output",action="store_true",help="Also govern an in-flight node writer limit through independent approvals")
    cli.add_argument("--prior",type=Path,help="Verify migration from the packaged schema-97 Admin service")
    cli.add_argument("--prior-sha256")
    cli.add_argument("--npm-cache",type=Path,help="Offline cache for the committed Admin browser fixture")
    args=cli.parse_args()
    if bool(args.prior)!=bool(args.prior_sha256) or (args.prior and not args.govern_output):
        cli.error("--prior and --prior-sha256 require --govern-output and each other")
    if args.static_site and not args.admin_repo:cli.error("--static-site requires --admin-repo")
    private=args.environment.resolve(strict=True);cfg=private/"identity/admin-config.json"
    if args.admin_repo:
        from admin_capacity_web_checkout import checkout
        selected=args.admin_repo.resolve(strict=True)
        node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
        admin,site=resources.enter_context(checkout(selected,node,args.npm_cache or selected/".local/npm-cache",args.static_site))
        reserve_origins(43112);subprocess.run([sys.executable,admin/"scripts/local-tls.py"],cwd=admin,check=True)
        for name,path in (("admin.schema.json","contracts/json-schema/admin.schema.json"),("admin.openapi.json","contracts/openapi/admin.v1.json")):
            assert json.loads((admin/"docs/contracts"/name).read_bytes())==json.loads((ROOT/path).read_bytes())
    from worker_fixture_build import prepare_admin_capacity
    prepared=prepare_admin_capacity(ROOT)
    print(json.dumps(prepared),flush=True)
    with ExitStack() as stack:
        programs=stack.enter_context(binaries(args.bin_directory));_,url=stack.enter_context(database(private/"database-url","orange_node_capacity_"))
        storage=Path(stack.enter_context(tempfile.TemporaryDirectory()));d=urlsplit(url)
        pg=dict(os.environ,PGHOST=d.hostname,PGPORT=str(d.port or 5432),PGUSER=unquote(d.username or ""),PGPASSWORD=unquote(d.password or ""),PGDATABASE=unquote(d.path[1:]),PGCONNECT_TIMEOUT="5")
        def sql(q):
            return subprocess.check_output([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-w","-X","-Atq","-v","ON_ERROR_STOP=1"],
                env=pg,input=q,text=True,timeout=10).strip()
        env=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_ADMIN_BIND="127.0.0.1:0",ORANGE_ADMIN_CONFIG_FILE=str(cfg))
        if args.prior:
            old=stack.enter_context(unpack_archive(args.prior.resolve(strict=True),args.prior_sha256))
            historic=stack.enter_context(listening(old/"bin/orange-admin-api",env,"Admin API"))
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="97"
            historical_node,historical_owner=str(uuid.uuid4()),str(uuid.uuid4())
            sql(f"""INSERT INTO owners(owner_id) VALUES('{historical_owner}');
                INSERT INTO nodes(node_id,owner_id,environment,region_id,state)
                VALUES('{historical_node}','{historical_owner}','dev','jp','offline');
                UPDATE artifact_upload_limits SET limit_override=7,fence=9 WHERE node_id='{historical_node}'""")
        api=stack.enter_context(listening(programs/"orange-admin-api",env,"Admin API"))
        def principal():
            who=str(uuid.uuid4());token=secrets.token_hex(32);csrf=secrets.token_hex(32)
            sql(f"""INSERT INTO admin_principals(principal_id,issuer,subject) VALUES('{who}','capacity-inspection-fixture','{who}');
                INSERT INTO admin_sessions(token_hash,principal_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{who}','{csrf}',t,t+900,t+1800 FROM (SELECT extract(epoch FROM now())::bigint t) clk""")
            return who,{"Cookie":"__Host-orange-admin="+token}
        def grant(who,kind,scope):
            sql(f"INSERT INTO admin_grants(principal_id,role,environment,scope_kind,scope_id,expires_at) SELECT '{who}','compute_operator','dev','{kind}','{scope}',extract(epoch FROM now())::bigint+900")
        if args.prior:
            from node_output_policy_acceptance import PolicyCase
            migrated=PolicyCase(api,json.loads(cfg.read_bytes())["admin_origin"],historical_node,sql,principal,grant,request)
            assert migrated.policy()==dict(scope=migrated.scope,node_id=historical_node,limit_override=7,effective_limit=7,target_version="output-limit-v1-7")
            assert migrated.receipt_count()==0
            assert sql(f"SELECT fence FROM artifact_upload_limits WHERE node_id='{historical_node}'")=="9"
            historical_status,_,raw=request(historic,f"/admin/v1/nodes/{historical_node}/capacity?"+migrated.query,"GET",migrated.mh,None)
            assert historical_status==200 and json.loads(raw)["output_limit"]==7
            sql(f"UPDATE artifact_upload_limits SET fence=fence+1 WHERE node_id='{historical_node}'")
            assert migrated.policy()["target_version"]=="output-limit-v1-7"
            print(json.dumps(dict(prior_schema=97,preserved_override=7,preserved_fence=9,old_reader=True,imported_receipts=0)),flush=True)
        who,auth=principal();other,foreign=principal()
        env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
        env.update(CARGO_NET_OFFLINE="true",ORANGE_TEST_DATABASE_URL=url,ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
                   ORANGE_ADMIN_NODE_CAPACITY_TEST="1",ORANGE_ADMIN_CAPACITY_EVIDENCE=str(storage))
        def run_owned(cmd,log,env,stdin=None):
            dest=stack.enter_context(log.open("w"))
            proc=subprocess.Popen(cmd,cwd=ROOT,env=env,stdin=subprocess.PIPE if stdin else subprocess.DEVNULL,stdout=dest,stderr=subprocess.STDOUT,text=True,start_new_session=True)
            def stop():
                if proc.poll() is not None:return
                if cmd[1:]==["scripts/check-worker-session.py"]:
                    (storage/"finish").touch(exist_ok=True)
                    try:proc.wait(timeout=6);return
                    except subprocess.TimeoutExpired:pass
                try:os.killpg(proc.pid,signal.SIGTERM)
                except ProcessLookupError:return
                try:proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid,signal.SIGKILL);proc.wait()
            stack.callback(stop)
            if stdin:proc.stdin.write(json.dumps(stdin));proc.stdin.close()
            return proc
        def until(file,proc,log,seconds):
            end=time.monotonic()+seconds
            while not file.is_file():
                if proc.poll() is not None:raise RuntimeError("Fixture exited before observation: "+log.read_text()[-1800:])
                if time.monotonic()>end:raise TimeoutError("Observation deadline: "+file.name)
                time.sleep(.05)
        log=storage/"workers.log";child=run_owned([sys.executable,"scripts/check-worker-session.py"],log,env)
        until(storage/"nodes.json",child,log,1200);info=json.loads((storage/"nodes.json").read_bytes())
        busy,lost=info["busy"],info["unknown"]
        for kind,scope in (("platform","platform"),("region","jp"),("tenant",info["owner"]),("resource",lost)):grant(who,kind,scope)
        grant(other,"region","us")
        def read(n,kind,scope,headers,status=200,extra=""):
            path="/admin/v1/nodes/"+quote(n,safe='')+"/capacity?"+urlencode(dict(environment="dev",scope_kind=kind,scope_id=scope))+extra
            code,meta,raw=request(api,path,headers=headers);data=json.loads(raw)
            assert code==status and meta["cache-control"]=="no-store",(status,code,data)
            if code==200:
                assert set(data)=={"scope","node_id","region_id","status","policy_generation","allocation","output_writers","output_limit","observed_at_unix"}
                assert data["node_id"]==n and data["scope"]==dict(environment="dev",kind=kind,scope_id=scope)
                assert int(data["observed_at_unix"])>0 and int(data["policy_generation"])>=0
            return data
        for kind,s in [("platform","platform"),("tenant",info["owner"]),("region","jp")]:
            v=read(busy,kind,s,auth);assert (v["allocation"],v["output_writers"],v["output_limit"])==("started","1",2)
        v=read(lost,"resource",lost,auth);assert v["allocation"]=="unknown" and v["output_writers"]=="0"
        read(lost,"region","jp",auth,404);read(str(uuid.uuid4()),"region","jp",auth,404);read(busy,"region","jp",foreign,403)
        read(busy,"region","jp",{},401);read(busy,"region","jp",{"Cookie":auth["Cookie"].replace("orange-admin","orange-user")},401)
        read(busy,"region","jp",auth,422,"&limit=5")
        captures=sql(f"SELECT count(*) FROM admin_audit WHERE principal_id='{who}' AND event_type='node.capacity_read'")
        assert captures=="4",captures
        if args.govern_output:
            from node_output_policy_acceptance import PolicyCase
            case=PolicyCase(api,json.loads(cfg.read_bytes())["admin_origin"],busy,sql,principal,grant,request)
            case.pause_during_write()
        (storage/"finish").write_text("reviewed")
        rc=child.wait(timeout=1200);raw=log.read_text();print(raw,flush=True)
        assert rc==0 and "1 passed; 0 failed" in raw and "node_capacity_observed: lost_assignment=unknown streaming_outputs=1 recovered_outputs=0" in raw
        assert read(busy,"region","jp",auth)["output_writers"]=="0"
        if args.govern_output:case.after_release()
        if args.govern_output:
            expired=PolicyCase(api,json.loads(cfg.read_bytes())["admin_origin"],busy,sql,principal,grant,request)
            # Start with a valid, scoped maker. Age only this separate fixture session to exercise the actual guard.
            draft=expired.draft({"mode":"set","limit":2})
            count=sql("SELECT count(*) FROM admin_actions")
            sql(f"UPDATE admin_sessions SET auth_time=auth_time-901 WHERE principal_id='{expired.maker}'")
            rejection=expired.call("POST","/admin/v1/actions",expired.mh,draft,str(uuid.uuid4()),status=403)
            assert rejection["code"]=="STEP_UP_REQUIRED" and sql("SELECT count(*) FROM admin_actions")==count
            print(json.dumps({"expired_step_up_denied":True,"new_admin_actions_after_denial":0,"separate_test_maker":True}),flush=True)
        if args.admin_repo:
            index=hashlib.sha256((site/"index.html").read_bytes()).hexdigest();blog=storage/"browser.log"
            fixture=dict(api=api,origin="https://127.0.0.1:43112",site=str(site),index=index,node=lost,cookie=foreign["Cookie"],ready=str(storage/"browsed"))
            browser=run_owned([node,admin/"apps/admin/scripts/real-node-capacity.mjs"],blog,dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"]),fixture)
            until(storage/"browsed",browser,blog,80)
            sql(f"UPDATE admin_grants SET revoked=true WHERE principal_id='{other}' AND scope_kind='region' AND scope_id='us'")
            rc=browser.wait(timeout=45);body=blog.read_text();print(body,flush=True);assert rc==0 and json.loads(body.splitlines()[-1])==dict(admin_capacity_index=index,unknown=True,revoked_hidden=True)
        if args.admin_repo and args.govern_output:
            web_policy=PolicyCase(api,json.loads(cfg.read_bytes())["admin_origin"],lost,sql,principal,grant,request)
            journal=storage/"policy-browser.log"
            inp=dict(api=api,origin="https://127.0.0.1:43112",site=str(site),index=index,node=lost,
                     maker=web_policy.mh["Cookie"],checker=web_policy.ch["Cookie"])
            process=run_owned([node,admin/"apps/admin/scripts/real-node-output-policy.mjs"],journal,
                              dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"]),inp)
            rc=process.wait(timeout=150);log_body=journal.read_text();print(log_body,flush=True)
            if rc:raise RuntimeError("Policy browser failed")
            observed=json.loads(log_body.splitlines()[-1])
            assert observed==dict(policy_index=index,submitted=True,independent_approval=True,executed=True,unknown_retained=True)
            assert web_policy.receipt_count()==1 and web_policy.policy()["effective_limit"]==0
            assert sql(f"SELECT maker_id||'|'||checker_id FROM node_output_policy_changes WHERE node_id='{lost}'")==web_policy.maker+'|'+web_policy.checker
        sql(f"UPDATE admin_grants SET revoked=true WHERE principal_id='{who}' AND scope_kind='region' AND scope_id='jp'")
        read(busy,"region","jp",auth,403)
        assert sql(f"SELECT count(*) FROM admin_audit WHERE principal_id='{who}' AND event_type='node.capacity_read'")=="5"
        if args.govern_output:
            assert sql("SELECT count(*) FROM admin_actions WHERE action_type<>'node.output_limit'")=="0"
            print(json.dumps(dict(node_policy_receipts=case.receipt_count(),running_writer_completed=True,stale_revision_rejected=True,
                                  reissued_checker_denied=True,competing_executions=1,device_commands=0)),flush=True)
        else:assert sql("SELECT count(*) FROM admin_actions")=="0"
    print(json.dumps(dict(routed_scope=True,published_once=True,unknown_preserved=True,write_commands=0,authorized_audits=5,browser=bool(args.admin_repo))),flush=True)

if __name__=="__main__":
    with ExitStack() as resources:main(resources)
