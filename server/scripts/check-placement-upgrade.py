#!/usr/bin/env python3.12
"""Migrate a genuine schema-91 user API job and verify the original receipt through the new installed API."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import tempfile
from urllib.parse import unquote,urlsplit
import uuid

from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries,unpack_archive

ROOT=Path(__file__).resolve().parents[1]
request=runpy.run_path(str(ROOT/"scripts/check-api-readiness.py"))["request"]


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--historical-schema",type=int,choices=(91,93),default=91,help="Expected schema in the provided original package")
    cli.add_argument("--prior",type=Path,required=True)
    cli.add_argument("--prior-sha256",required=True)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path,help="Current source-built binaries; default selects the verified current archive")
    args=cli.parse_args()
    private=args.environment.resolve(strict=True);cfg=private/"identity/user-config.json"
    psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
    with unpack_archive(args.prior.resolve(strict=True),args.prior_sha256) as prior,binaries(args.bin_directory) as current,\
            database(private/"database-url","orange_region_upgrade_") as (_,url),tempfile.TemporaryDirectory() as raw:
        db=urlsplit(url);pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),
                                PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]),PGCONNECT_TIMEOUT="5")
        def sql(query):
            return subprocess.check_output([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],text=True,input=query,env=pg,timeout=20).strip()
        env=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_USER_CONFIG_FILE=str(cfg),
                 ORANGE_USER_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=raw)
        owner,budget,inv,quote,session,key,node,profile=[str(uuid.uuid4()) for _ in range(8)]
        token,csrf=secrets.token_hex(32),secrets.token_hex(32)
        headers={"Cookie":"__Host-orange-user="+token,"X-CSRF-Token":csrf,"Origin":json.loads(cfg.read_bytes())["user_origin"],
                 "Content-Type":"application/json","Idempotency-Key":key}
        body={"root_budget_id":budget,"invocation_id":inv,"purpose":"primary","quote_id":quote,"request_projection_digest":"a"*64}
        route=f"/api/v1/owners/{owner}/jobs"
        def facts():
            return sql(f"""SELECT json_build_array(
                (SELECT json_build_array(gift,reserved_gift) FROM wallets WHERE owner_id='{owner}'),
                (SELECT reserved FROM budget_roots WHERE root_budget_id='{budget}'),
                (SELECT count(*) FROM ledger_transactions WHERE owner_id='{owner}'),
                (SELECT count(*) FROM jobs WHERE owner_id='{owner}'),
                (SELECT count(*) FROM outbox WHERE owner_id='{owner}'))""")
        old=prior/"bin/orange-user-api"
        with listening(old,env,"User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")==str(args.historical_schema)
            sql(f"""BEGIN;
                INSERT INTO owners(owner_id) VALUES('{owner}');
                INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{owner}','regional-upgrade','{owner}','{owner}');
                INSERT INTO wallets(owner_id,gift) VALUES('{owner}',1000);
                INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('{node}','{owner}','dev','local-old','offline');
                INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{budget}','{owner}','fixture',1000);
                INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                  VALUES('{quote}','{owner}','{budget}','{inv}','{'a'*64}','ordinary-historical',7,now()+interval '30 minutes');
                WITH pin AS (INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
                    VALUES('{profile}','model-test','{'b'*64}','{'c'*64}') RETURNING execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
                INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest) SELECT * FROM pin;
                INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline)
                    VALUES('{quote}','{node}','{profile}','{'a'*64}',now()+interval '1 hour');
                INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                  SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{session}','{owner}','{csrf}',t,t+600,t+900
                  FROM (SELECT extract(epoch FROM now())::bigint t) clock;
                COMMIT;""")
            status,_,data=request(api,route,"POST",headers,body)
            assert status==200 and json.loads(data)["reserved"]=="7"
            receipt=json.loads(data);before=facts();assert json.loads(before)[:4]==[[993,7],7,1,1]
        with listening(current/"orange-user-api",env,"User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")==str(max(int(p.name.split('_',1)[0]) for p in (ROOT.parent/'services/control-plane/migrations').glob('*.sql')))
            assert sql(f"SELECT num_nonnulls(placement_region,placement_model,placement_ceiling) FROM quote_execution_plans WHERE quote_id='{quote}'")=="0"
            assert sql("SELECT count(*) FROM live_text_job_locations")=="0"
            status,_,data=request(api,route,"POST",headers,body)
            assert status==200 and json.loads(data)==receipt and before==facts()
            sql(f"UPDATE nodes SET region_id='us' WHERE node_id='{node}'")
            status,_,data=request(api,route+'/'+receipt["job_id"],headers=headers)
            assert status==200 and json.loads(data)==receipt and before==facts()
        old_run=subprocess.run([old,"--migrate-development"],env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=30)
        assert old_run.returncode!=0 and before==facts()
    print(json.dumps({"historical_schema":args.historical_schema,"preserved_jobs":1,"original_hold":7,"replay_added_holds":0,
                      "historical_placement_invented":False,"older_writer_refused":True}),flush=True)


if __name__=="__main__":main()
