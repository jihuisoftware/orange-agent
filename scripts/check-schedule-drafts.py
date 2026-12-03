#!/usr/bin/env python3.12
"""Verify creator-scoped schedule drafts with independent login sessions and a real service restart."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import selectors
import time
import tempfile
from urllib.parse import unquote,urlsplit
import uuid

from acceptance_origins import reserve_origins
from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
request=runpy.run_path(str(ROOT/"scripts/check-api-readiness.py"))["request"]
def uid():return str(uuid.uuid4())


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--environment",type=Path,default=ROOT/".local")
    ap.add_argument("--bin-directory",type=Path)
    ap.add_argument("--web-repo",type=Path)
    ap.add_argument("--static-site",type=Path)
    args=ap.parse_args()
    if args.static_site and not args.web_repo:ap.error("--static-site requires --web-repo")
    private=args.environment.resolve(strict=True);config=private/"identity/user-config.json"
    origin=json.loads(config.read_bytes())["user_origin"]
    schema=json.loads((ROOT/"contracts/json-schema/schedule-drafts.schema.json").read_bytes())
    api=json.loads((ROOT/"contracts/openapi/schedule-drafts.v1.json").read_bytes())
    assert api["components"]["schemas"]==json.loads(json.dumps(schema["$defs"]).replace("#/$defs/","#/components/schemas/"))
    if args.web_repo:
        web=args.web_repo.resolve(strict=True);site=(args.static_site or web/"apps/web/dist").resolve(strict=True)
        assert json.loads((web/"docs/contracts/schedule-drafts.schema.json").read_bytes())==schema
        assert json.loads((web/"docs/contracts/schedule-drafts.openapi.json").read_bytes())==api
        node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        assert origin=="https://127.0.0.1:43122" and subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
        reserve_origins(43122)
        subprocess.run([os.sys.executable,web/"scripts/local-tls.py"],cwd=web,check=True)
    with binaries(args.bin_directory) as bin_dir,database(private/"database-url","orange_schedule_drafts_") as (_,url),tempfile.TemporaryDirectory() as storage:
        db=urlsplit(url);pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]),PGCONNECT_TIMEOUT="5")
        def sql(query):
            return subprocess.check_output([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-X","-w","-Atq","-v","ON_ERROR_STOP=1"],env=pg,input=query,text=True,timeout=20).strip()
        env=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(config),ORANGE_ARTIFACT_ROOT=storage,ORANGE_ENV="development",ORANGE_USER_BIND="127.0.0.1:0")
        exe=bin_dir/"orange-user-api"
        alice,bob,team,root,personal,org_item=map(lambda _:uid(),range(6))
        def session(user):
            token,csrf=secrets.token_hex(32),secrets.token_hex(32)
            sql(f"""INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{uid()}','{user}','{csrf}',t,t+900,t+1800 FROM (SELECT EXTRACT(epoch FROM now())::bigint t) clock""")
            return {"Cookie":"__Host-orange-user="+token,"X-CSRF-Token":csrf,"Origin":origin,"Content-Type":"application/json"}
        def call(origin,method,path,h,body=None,key=None,expected=(200,)):
            hdr={**h,**({"Idempotency-Key":key} if key else {})}
            status,meta,raw=request(origin,path,method,hdr,body)
            assert meta.get("cache-control")=="no-store" and status in expected,(method,path,status,expected,raw[:256])
            return status,json.loads(raw)
        path=lambda owner:"/api/v1/owners/"+owner+"/schedule-drafts"
        purl=path(alice)+"/"+personal;turl=path(team)+"/"+org_item
        count="SELECT json_build_array((SELECT count(*) FROM jobs),(SELECT count(*) FROM cloud_runs),(SELECT count(*) FROM ledger_transactions),(SELECT count(*) FROM outbox))"
        with listening(exe,env,"User API") as base:
            sql(f"""INSERT INTO owners(owner_id) VALUES ('{alice}'),('{bob}'),('{team}');
                INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{alice}','draft-fixture','{alice}','{alice}'),('{bob}','draft-fixture','{bob}','{bob}');
                INSERT INTO organizations(organization_id,name) VALUES('{team}','Schedule fixtures');
                INSERT INTO memberships(organization_id,user_id,role) VALUES('{team}','{alice}','member'),('{team}','{bob}','admin');
                INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{root}','{team}','drafted',1000);
                INSERT INTO budget_user_grants(root_budget_id,user_id,can_submit) VALUES('{root}','{alice}',true);""")
            h1,h2,other=session(alice),session(alice),session(bob)
            before=sql(count)
            _,templates=call(base,"GET","/api/v1/agent/schedules/templates",h1)
            template,=[t["pin"] for t in templates["templates"] if t["pin"]["id"]=="orange.text-summary"]
            spec=dict(template=template,executor=dict(kind="local_host",id="local-device"),requested_resources=["doc-2","doc-1"],
                      calendar=dict(weekdays=[5,1,3],time_zone="Asia/Shanghai",first_minute=540,last_minute=540,every_minutes=15),
                      per_run_limit="0",daily_limit="0",run_minutes=10,budget_root_id=None)
            create=dict(expected_revision="0",spec=spec)
            def concurrent(calls):
                with ThreadPoolExecutor(max_workers=2) as threads:return list(threads.map(lambda c:call(base,*c),calls))
            key=uid()
            both=concurrent([("PUT",purl,h,create,key) for h in (h1,h2)])
            assert both[0]==both[1] and both[0][1]==dict(schedule_id=personal,applied_revision="1",applied_state="draft")
            def forecast(base,p,rev,headers=h1,expected=(200,)):
                return call(base,"GET",p+"/forecast?revision="+rev+"&as_of_utc=2025-10-30T00%3A00%3A00Z&limit=3",headers,expected=expected)[1]
            def projected_ids(data,owner,schedule):
                assert data["owner_id"]==owner and data["schedule_id"]==schedule and data["creator_id"]==alice
                assert data["as_of_utc"]=="2025-10-30T00:00:00Z" and data["tzdb_version"] and data["time_zone"]=="Asia/Shanghai"
                slots=data["upcoming"];assert len(slots)==3
                stamps=[v["slot"]["scheduled_utc"] for v in slots];assert sorted(set(stamps))==stamps
                expected=[hashlib.sha256(b"orange-request-v1\0schedule.calendar-occurrence.v1\0"+
                    json.dumps([owner,schedule,t],separators=(",",":")).encode()).hexdigest() for t in stamps]
                assert [v["occurrence_id"] for v in slots]==expected
                return expected
            first_forecast=forecast(base,purl,"1")
            original_ids=projected_ids(first_forecast,alice,personal)
            assert first_forecast["revision"]=="1" and forecast(base,purl,"1",h2)==first_forecast
            version1=both[0][1]
            _,f=call(base,"GET",purl,h2);assert f["spec"]["calendar"]["weekdays"]==[1,3,5] and f["spec"]["requested_resources"]==["doc-1","doc-2"]
            def versions(base,url,h,limit=1,cursor=None,expected=(200,)):
                query="?limit="+str(limit)+(("&cursor="+cursor) if cursor else "")
                return call(base,"GET",url+"/versions"+query,h,expected=expected)[1]
            base_history=versions(base,purl,h1)
            assert base_history["owner_id"]==base_history["creator_id"]==alice and base_history["schedule_id"]==personal
            assert base_history["anchor_revision"]==base_history["first_retained_revision"]=="1"
            head,=base_history["versions"]
            assert head["capture"]=="change" and head["revision"]=="1" and head["review"]["resource_count"]==2
            assert head["review"]["executor_kind"]=="local_host" and head["review"]["run_minutes"]==10
            assert not base_history["earlier_versions_unavailable"] and base_history["next_cursor"] is None
            assert all(value not in json.dumps(head) for value in ["local-device","doc-1","doc-2","budget_root_id","requested_resources"])
            _,bad=call(base,"PUT",purl,h2,{**create,"spec":{**spec,"run_minutes":11}},key,(409,));assert bad["code"]=="IDEMPOTENCY_CONFLICT"
            concurrent_edits=[("PUT",purl,h,dict(expected_revision="1",spec={**spec,"run_minutes":n}),uid(),(200,409)) for h,n in [(h1,20),(h2,25)]]
            edits=concurrent(concurrent_edits);assert sorted(s for s,_ in edits)==[200,409]
            assert [v for s,v in edits if s==200][0]["applied_revision"]=="2"
            page=versions(base,purl,h1);older=page["next_cursor"]
            assert page["anchor_revision"]=="2" and page["versions"][0]["revision"]=="2" and older
            assert versions(base,purl,h2,cursor=older)["versions"]==base_history["versions"]
            versions(base,purl,h2,cursor=older[:-1]+("a" if older[-1]!="a" else "b"),expected=(422,))
            assert forecast(base,purl,"1",expected=(409,))["code"]=="SCHEDULE_REVISION_CONFLICT"
            assert projected_ids(forecast(base,purl,"2"),alice,personal)==original_ids
            call(base,"GET",purl+"/forecast?revision=2&as_of_utc=now",h1,expected=(422,))
            call(base,"GET",purl+"/forecast?revision=2&as_of_utc=2025-10-30T00%3A00%3A00Z&limit=17",h1,expected=(422,))
            call(base,"GET",purl+"/forecast?revision=2&as_of_utc=2025-10-30T00%3A00%3A00Z&execute=true",h1,expected=(422,))
            assert call(base,"PUT",purl,h2,create,key)[1]==version1
            call(base,"PUT",path(alice)+"/"+uid(),h1,dict(expected_revision="0",spec={**spec,"state":"enabled"}),uid(),(422,))
            for bad_spec in [dict(spec,run_minutes=61),dict(spec,per_run_limit="20"),dict(spec,requested_resources=["a","a"]),
                             dict(spec,template={**template,"digest":"0"*64}),dict(spec,budget_root_id=root),dict(spec,authorization_id="invented")]:
                code=403 if bad_spec.get("budget_root_id")==root else 422
                call(base,"PUT",path(alice)+"/"+uid(),h1,dict(expected_revision="0",spec=bad_spec),uid(),(code,))
            team_spec={**spec,"budget_root_id":root,"per_run_limit":"12","daily_limit":"120","executor":dict(kind="managed_host",id="requested-host")}
            call(base,"PUT",turl,h1,dict(expected_revision="0",spec=team_spec),uid())
            call(base,"GET",turl,other,expected=(404,))
            call(base,"PUT",turl,other,dict(expected_revision="1",spec=team_spec),uid(),(404,))
            assert call(base,"GET",path(team),other)[1]["drafts"]==[]
            call(base,"GET",purl,other,expected=(403,))
            call(base,"PUT",turl,{**h1,"X-CSRF-Token":"invalid"},dict(expected_revision="1",spec=team_spec),uid(),(403,))
            second=uid();call(base,"PUT",path(alice)+"/"+second,h1,create,uid())
            assert not set(projected_ids(forecast(base,path(alice)+"/"+second,"1"),alice,second)).intersection(original_ids)
            assert not set(projected_ids(forecast(base,turl,"1"),team,org_item)).intersection(original_ids)
            forecast(base,turl,"1",other,(404,))
            forecast(base,purl,"2",other,(403,))
            versions(base,turl,other,expected=(404,));versions(base,purl,other,expected=(403,))
            versions(base,path(alice)+"/"+second,h1,cursor=older,expected=(422,))
            first_page=call(base,"GET",path(alice)+"?limit=1",h1)[1]
            last_page=call(base,"GET",path(alice)+"?limit=1&after="+first_page["next_cursor"],h2)[1]
            assert {first_page["drafts"][0]["schedule_id"],last_page["drafts"][0]["schedule_id"]}=={personal,second} and last_page["next_cursor"] is None
            assert sql(f"SELECT reserved FROM budget_roots WHERE root_budget_id='{root}'")=="0"
        with listening(exe,env,"User API") as base:
            assert call(base,"GET",purl,h2)[1]["revision"]=="2"
            assert versions(base,purl,h2,cursor=older)["versions"]==base_history["versions"]
            assert projected_ids(forecast(base,purl,"2",h2),alice,personal)==original_ids
            def browser_check(readonly):
                f=dict(readonly=readonly,active_draft=org_item,api=base,site=str(site),index_sha256=hashlib.sha256((site/"index.html").read_bytes()).hexdigest(),cookie=h1["Cookie"],owner=alice,team=team)
                proc=subprocess.run([node,web/"apps/web/scripts/real-schedule-drafts.mjs"],cwd=web,input=json.dumps(f),
                    env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"]),stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=180)
                print(proc.stdout,flush=True);proc.check_returncode();marker=json.loads(proc.stdout.splitlines()[-1])
                if readonly:
                    assert marker==dict(draft_index=f["index_sha256"],viewer_has_content=True,viewer_has_write=False,viewer_forecast=True,viewer_history=True)
                else:
                    assert marker==dict(draft_index=f["index_sha256"],personal_reopened=True,team_reopened=True,cancelled=True,conflicting_edit_denied=True,stable_forecast=True,version_history=True,canonical_saved_zone=True)
            if args.web_repo:browser_check(False)
            sql(f"UPDATE memberships SET role='viewer' WHERE organization_id='{team}' AND user_id='{alice}'")
            readonly=call(base,"GET",path(team),h1)[1]
            assert not readonly["can_manage"] and any(d["schedule_id"]==org_item and d["state"]=="draft" for d in readonly["drafts"])
            call(base,"POST",turl+"/cancel",h1,{"expected_revision":"1"},uid(),(403,))
            if args.web_repo:browser_check(True)
            sql(f"UPDATE memberships SET role='member' WHERE organization_id='{team}' AND user_id='{alice}'")
            sql(f"UPDATE budget_user_grants SET can_submit=false WHERE root_budget_id='{root}' AND user_id='{alice}'")
            call(base,"PUT",turl,h2,dict(expected_revision="1",spec=team_spec),uid(),(403,))
            cancel_key=uid()
            cancelled=call(base,"POST",turl+"/cancel",h1,{"expected_revision":"1"},cancel_key)[1]
            assert forecast(base,turl,"2",expected=(410,))["code"]=="SCHEDULE_DRAFT_CANCELLED"
            team_versions=versions(base,turl,h1,limit=2)
            assert [v["state"] for v in team_versions["versions"]]==["cancelled","draft"] and team_versions["next_cursor"] is None
            assert all(s not in json.dumps(team_versions["versions"]) for s in ["requested-host",root,"doc-1","doc-2"])
            assert cancelled==dict(schedule_id=org_item,applied_revision="2",applied_state="cancelled")
            assert call(base,"POST",turl+"/cancel",h2,{"expected_revision":"1"},cancel_key)[1]==cancelled
            call(base,"PUT",turl,h1,dict(expected_revision="2",spec=team_spec),uid(),(409,))
            def withdraw():
                sql(f"UPDATE memberships SET active=false WHERE organization_id='{team}' AND user_id='{alice}'")
            if args.web_repo:
                fixture=dict(observe_loss=True,active_draft=org_item,api=base,site=str(site),
                    index_sha256=hashlib.sha256((site/"index.html").read_bytes()).hexdigest(),cookie=h1["Cookie"],owner=alice,team=team)
                proc=subprocess.Popen([node,web/"apps/web/scripts/real-schedule-drafts.mjs"],cwd=web,
                    env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"]),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
                try:
                    proc.stdin.write(json.dumps(fixture).encode());proc.stdin.close();proc.stdin=None
                    prefix=b"";deadline=time.monotonic()+60
                    with selectors.DefaultSelector() as sel:
                        sel.register(proc.stdout,selectors.EVENT_READ)
                        while b"SCHEDULE_HISTORY_VISIBLE" not in prefix.splitlines():
                            if time.monotonic()>=deadline:raise TimeoutError("Browser did not observe the authorized history")
                            if not sel.select(1):continue
                            chunk=os.read(proc.stdout.fileno(),4096)
                            if not chunk or len(prefix)>65536:raise RuntimeError("Browser history handshake failed: "+prefix.decode(errors="replace")[-800:])
                            prefix+=chunk
                    withdraw()
                    rest,_=proc.communicate(timeout=80);print((prefix+rest).decode(),flush=True)
                    assert proc.returncode==0 and json.loads(rest.splitlines()[-1])==dict(draft_index=fixture["index_sha256"],withdrawn_history_hidden=True,cold_reload_denied=True)
                finally:
                    if proc.poll() is None:proc.kill();proc.wait()
                    proc.stdout.close()
            else:withdraw()
            call(base,"GET",turl,h1,expected=(403,))
            call(base,"POST",turl+"/cancel",h1,{"expected_revision":"1"},cancel_key,(403,))
            forecast(base,turl,"2",expected=(403,))
            versions(base,turl,h1,expected=(403,))
            assert sql(f"SELECT count(*) FROM agent_schedule_draft_versions WHERE owner_id='{alice}' AND schedule_id='{personal}'")== "2"
            assert before==sql(count)
            assert sql(f"SELECT count(*) FROM agent_schedule_draft_receipts WHERE schedule_id='{personal}'")=="2"
    print(json.dumps(dict(concurrent_create_receipts=1,conflicting_edits_committed=1,restart_revision=2,terminal_replay=True,revoked_scope_denied=True,viewer_cannot_manage=True,
                          live_history_withdrawal=bool(args.web_repo),retained_versions=True,private_request_ids_omitted=True,restart_cursor_preserved=True,saved_revision_verified=True,stable_occurrence_ids=3,forecast_revocation_denied=True,runs_jobs_ledger_outbox_unchanged=True,browser=bool(args.web_repo))),flush=True)


if __name__=="__main__":main()
