#!/usr/bin/env python3.12
"""Check a fixed calendar and missed-run policy on the real loopback user API with optional private Chrome."""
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

from acceptance_origins import reserve_origins
from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
request=runpy.run_path(str(ROOT/"scripts/check-api-readiness.py"))["request"]
ROUTE="/api/v1/agent/schedules/preview-calendar"


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path,help="Source binaries; otherwise verify and extract the package for this commit")
    cli.add_argument("--web-repo",type=Path)
    cli.add_argument("--static-site",type=Path)
    cli.add_argument("--local-agent",type=Path,help="Compare every reviewed local Runtime CLI response with the authenticated User API")
    args=cli.parse_args()
    if args.static_site and not args.web_repo:cli.error("--static-site requires --web-repo")
    private=args.environment.resolve(strict=True)
    cfg=private/"identity/user-config.json"
    origin=json.loads(cfg.read_bytes())["user_origin"]
    if args.web_repo:
        assert origin=="https://127.0.0.1:43122"
        web=args.web_repo.resolve(strict=True);node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
        reserve_origins(43122)
        subprocess.run([os.sys.executable,web/"scripts/local-tls.py"],cwd=web,check=True)
        site=(args.static_site or web/"apps/web/dist").resolve(strict=True)
    schema=json.loads((ROOT/"contracts/json-schema/schedule-calendar.schema.json").read_bytes())
    api=json.loads((ROOT/"contracts/openapi/schedule-calendar.v1.json").read_bytes())
    assert api["components"]["schemas"]==json.loads(json.dumps(schema["$defs"]).replace("#/$defs/","#/components/schemas/"))
    if args.web_repo:
        assert json.loads((web/"docs/contracts/schedule-calendar.schema.json").read_bytes())==schema
        assert json.loads((web/"docs/contracts/schedule-calendar.openapi.json").read_bytes())==api
    with binaries(args.bin_directory) as programs, database(private/"database-url","orange_calendar_") as (_,url), tempfile.TemporaryDirectory() as storage:
        u=urlsplit(url)
        pg=dict(os.environ,PGHOST=u.hostname,PGPORT=str(u.port or 5432),PGUSER=unquote(u.username or ""),PGPASSWORD=unquote(u.password or ""),PGDATABASE=unquote(u.path[1:]),PGCONNECT_TIMEOUT="5")
        def sql(query):
            return subprocess.check_output([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-X","-w","-Atq","-v","ON_ERROR_STOP=1"],
                                          env=pg,input=query,text=True,timeout=20).strip()
        env=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_USER_CONFIG_FILE=str(cfg),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=storage)
        user,session=[str(uuid.uuid4()) for _ in range(2)]
        token,csrf=secrets.token_hex(32),secrets.token_hex(32)
        headers={"Cookie":"__Host-orange-user="+token,"Origin":origin,"Content-Type":"application/json","X-CSRF-Token":csrf,"Idempotency-Key":"preview"}
        rule=dict(time_zone="America/New_York",weekdays=list(range(1,8)),first_minute=90,last_minute=90,every_minutes=15)
        body=dict(rule=rule,as_of_utc="2025-11-02T05:00:00Z",effect="read_only",limit=2)
        with listening(programs/"orange-user-api",env,"User API") as service:
            sql(f"""WITH o AS (INSERT INTO owners(owner_id) VALUES('{user}') RETURNING owner_id)
                INSERT INTO users(user_id,issuer,subject,personal_owner_id) SELECT owner_id,'calendar-fixture',owner_id,owner_id FROM o;
                INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{session}','{user}','{csrf}',t,t+600,t+1800 FROM (SELECT extract(epoch FROM now())::bigint t) origin;""")
            count="SELECT json_build_array((SELECT count(*) FROM jobs),(SELECT count(*) FROM cloud_runs),(SELECT count(*) FROM ledger_transactions),(SELECT count(*) FROM outbox))"
            before=sql(count)
            def call(payload,status=200,h=None):
                code,meta,raw=request(service,ROUTE,"POST",headers if h is None else h,payload)
                assert code==status and meta["cache-control"]=="no-store",(code,status,raw[:256])
                return json.loads(raw)
            local_cases=0
            if args.local_agent:
                from calendar_interop import local_calendar
                vectors=json.loads((ROOT/"contracts/fixtures/calendar-interop.v1.json").read_bytes())
                local=local_calendar(args.local_agent,vectors)
                for case,observed in zip(vectors["cases"],local,strict=True):
                    assert call(case["preview"])==observed,case["name"]
                local_cases=len(local)
            fold=call(body);assert call(body)==fold
            assert fold["upcoming"]==[
                dict(local_time="2025-11-02T01:30:00",scheduled_utc="2025-11-02T05:30:00Z",utc_offset_seconds=-14400,first_of_fold=True),
                dict(local_time="2025-11-03T01:30:00",scheduled_utc="2025-11-03T06:30:00Z",utc_offset_seconds=-18000,first_of_fold=False)]
            assert fold["tzdb_version"] and fold["catch_up"] is None
            spring=call({**body,"as_of_utc":"2025-03-08T08:00:00Z","rule":{**rule,"first_minute":150,"last_minute":150}})
            assert spring["upcoming"][0]["scheduled_utc"]=="2025-03-10T06:30:00Z"
            interval={**body,"rule":{k:v for k,v in dict(rule,first_minute=0,last_minute=1439).items() if k!="time_zone"},
                      "as_of_utc":"2025-02-01T00:38:00Z","processed_through_utc":"2015-01-01T00:00:00Z"}
            due=call(interval)
            assert due["time_zone"]=="Asia/Shanghai" and due["catch_up"]["scheduled_utc"]=="2025-02-01T00:30:00Z"
            assert call(dict(interval,effect="may_write"))["catch_up"] is None
            rolled=call(dict(interval,processed_through_utc="2025-02-01T01:00:00Z"))
            assert rolled["catch_up"] is None and rolled["upcoming"][0]["scheduled_utc"]=="2025-02-01T01:15:00Z"
            for bad in (dict(body,limit=17),dict(body,owner=user),dict(body,rule=dict(rule,weekdays=[0])),dict(body,rule=dict(rule,every_minutes=1)),dict(body,rule=dict(rule,time_zone="unknown/test"))):
                call(bad,422)
            call(body,401,{k:v for k,v in headers.items() if k!="Cookie"})
            call(body,403,{**headers,"X-CSRF-Token":"invalid"})
            call(body,403,{**headers,"Origin":"https://invalid.example"})
            if args.web_repo:
                f=dict(api=service,cookie=headers["Cookie"],index_sha256=hashlib.sha256((site/"index.html").read_bytes()).hexdigest(),site=str(site))
                proc=subprocess.run([node,web/"apps/web/scripts/real-schedule-calendar.mjs"],cwd=web,input=json.dumps(f),
                    env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"]),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=150)
                print(proc.stdout,flush=True);proc.check_returncode()
                observed=json.loads(proc.stdout.splitlines()[-1])
                assert observed==dict(calendar_index=f["index_sha256"],gap=True,fold=True,read_catchup=True,write_catchup=False,zone=fold["tzdb_version"])
            sql(f"UPDATE user_sessions SET revoked=true WHERE session_id='{session}'")
            call(body,401)
            assert before==sql(count)
        if args.local_agent:print(json.dumps(dict(local_api_parity=local_cases,pinned_tzdb=fold["tzdb_version"],model_launched=False)),flush=True)
        print(json.dumps(dict(tzdb=fold["tzdb_version"],gap_skipped=True,fold_once=True,rollback_after_watermark=True,latest_read_only_catchup=True,
                              jobs_runs_ledger_outbox_unchanged=True,browser=bool(args.web_repo))),flush=True)


if __name__=="__main__":main()
