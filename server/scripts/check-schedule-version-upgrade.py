#!/usr/bin/env python3.12
"""Exercise actual schema-102 and schema-103 User APIs, migration rollback, legacy history gaps, and anchored paging."""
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
    cli=argparse.ArgumentParser()
    cli.add_argument("--prior",type=Path,required=True);cli.add_argument("--prior-sha256",required=True)
    cli.add_argument("--environment",type=Path,default=ROOT/".local");cli.add_argument("--bin-directory",type=Path)
    args=cli.parse_args();private=args.environment.resolve(strict=True);config=private/"identity/user-config.json"
    expected_schema=max(int(p.name.split('_',1)[0]) for p in (ROOT.parent/'services/control-plane/migrations').glob('*.sql'))
    uid=lambda:str(uuid.uuid4())
    with unpack_archive(args.prior.resolve(strict=True),args.prior_sha256) as prior,binaries(args.bin_directory) as current,\
         database(private/"database-url","orange_schedule_versions_") as (_,url),tempfile.TemporaryDirectory() as temp:
        db=urlsplit(url);pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]))
        psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        def sql(query,reject=False):
            proc=subprocess.run([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],env=pg,input=query,capture_output=True,text=True,timeout=20)
            if reject:
                assert proc.returncode and "immutable" in proc.stderr;return
            proc.check_returncode();return proc.stdout.strip()
        env=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_USER_CONFIG_FILE=str(config),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
        for folder in ["old-store","current-store"]:(Path(temp)/folder).mkdir(mode=0o700)
        old_env=dict(env,ORANGE_ARTIFACT_ROOT=str(Path(temp)/"old-store"));new_env=dict(env,ORANGE_ARTIFACT_ROOT=str(Path(temp)/"current-store"))
        owner,schedule=uid(),uid();token,csrf=secrets.token_hex(32),secrets.token_hex(32)
        base_headers={"Cookie":"__Host-orange-user="+token,"X-CSRF-Token":csrf,"Origin":json.loads(config.read_bytes())["user_origin"],"Content-Type":"application/json"}
        path=f"/api/v1/owners/{owner}/schedule-drafts/{schedule}"
        def call(api,method,route,body=None,key=None):
            code,headers,raw=request(api,route,method,{**base_headers,**({"Idempotency-Key":key} if key else {})},body)
            assert code==200 and headers.get("cache-control")=="no-store",(code,route)
            return json.loads(raw)
        counts="SELECT json_build_array((SELECT count(*) FROM cloud_runs),(SELECT count(*) FROM jobs),(SELECT count(*) FROM ledger_transactions),(SELECT count(*) FROM outbox))"
        with listening(prior/"bin/orange-user-api",old_env,"User API") as old:
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="102"
            sql(f"""INSERT INTO owners(owner_id) VALUES('{owner}');
              INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{owner}','sdk-upgrade','{owner}','{owner}');
              INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
              SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{uid()}','{owner}','{csrf}',t,t+900,t+1800 FROM (SELECT EXTRACT(epoch FROM now())::bigint t) clock;""")
            template,=[r["pin"] for r in call(old,"GET","/api/v1/agent/schedules/templates")["templates"] if r["pin"]["id"]=="orange.text-summary"]
            spec=dict(template=template,executor=dict(kind="local_host",id="secret-host-fixture"),requested_resources=["secret-resource-fixture"],
                 calendar=dict(time_zone="Asia/Tokyo",weekdays=[1],first_minute=540,last_minute=540,every_minutes=15),
                 per_run_limit="0",daily_limit="0",run_minutes=10,budget_root_id=None)
            def put(api,old_rev,minutes,key):
                return call(api,"PUT",path,dict(expected_revision=str(old_rev),spec={**spec,"run_minutes":minutes}),key)
            key1,key2=uid(),uid()
            put(old,0,10,key1);old_reply=put(old,1,20,key2)
            facts=sql(counts);before=sql("SELECT revision,state,spec::text FROM agent_schedule_drafts")
            sql("CREATE TABLE agent_schedule_draft_versions(fixture text); INSERT INTO agent_schedule_draft_versions VALUES('preserve')")
            bad=subprocess.run([current/"orange-user-api"],env=new_env,capture_output=True,timeout=25)
            assert b"STARTUP_MIGRATION_FAILED" in bad.stderr, "Expected an actual failed migration"
            assert bad.returncode and sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="102"
            assert sql("SELECT * FROM agent_schedule_draft_versions")=="preserve" and sql("SELECT to_regprocedure('schedule_draft_review(jsonb)') IS NULL")=="t"
            assert sql("SELECT revision,state,spec::text FROM agent_schedule_drafts")==before
            sql("DROP TABLE agent_schedule_draft_versions")
            with listening(current/"orange-user-api",new_env,"User API") as new:
                assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")==str(expected_schema)
                assert sql("SELECT success FROM _sqlx_migrations WHERE version=103")=="t"
                def page(cursor=None):return call(new,"GET",path+"/versions?limit=1"+("&cursor="+cursor if cursor else ""))
                first=page();r,=first["versions"]
                assert (first["first_retained_revision"],first["anchor_revision"],first["next_cursor"],first["earlier_versions_unavailable"])==("2","2",None,True)
                assert r["capture"]=="migration_head" and r["review"]["run_minutes"]==20
                key3=uid();assert put(old,2,30,key3)["applied_revision"]=="3"
                latest=page();cursor=latest["next_cursor"]
                assert latest["versions"][0]["capture"]=="change" and latest["versions"][0]["review"]["run_minutes"]==30 and cursor
                terminal=call(new,"POST",path+"/cancel",{"expected_revision":"3"},uid());assert terminal["applied_revision"]=="4"
                prior_page=page(cursor);assert prior_page["anchor_revision"]=="3" and prior_page["versions"]==first["versions"]
                assert page()["versions"][0]["state"]=="cancelled" and put(old,1,20,key2)==old_reply
                stored=sql("SELECT review::text FROM agent_schedule_draft_versions ORDER BY revision")
                assert all(x not in stored for x in ("secret-host-fixture","secret-resource-fixture","budget_root_id","requested_resources"))
                for stmt in ["UPDATE agent_schedule_draft_versions SET state='draft'","DELETE FROM agent_schedule_draft_versions","TRUNCATE agent_schedule_draft_versions"]:sql(stmt,True)
                assert sql("SELECT count(*) FROM agent_schedule_draft_versions")=="3" and sql(counts)==facts
        print(json.dumps(dict(schema_before=102,schema_after=expected_schema,verified_schedule_migration=103,legacy_head_only=True,missing_revision_reported=True,rollback_preserved=True,
                              old_online_writer_captured=True,anchored_after_cancel=True,old_receipt_no_new_version=True,immutable_operations_refused=3,
                              private_references_absent=True,side_effect_counts_unchanged=True)),flush=True)
if __name__=="__main__":main()
