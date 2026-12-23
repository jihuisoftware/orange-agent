#!/usr/bin/env python3.12
"""Exercise authoritative open-job limits with two real User APIs, independent sessions and a schema-94 upgrade."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import runpy
import secrets
import shutil
import subprocess
import tempfile
import uuid
from urllib.parse import unquote,urlsplit

from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries,unpack_archive

ROOT=Path(__file__).resolve().parents[1]
request=runpy.run_path(str(ROOT/"scripts/check-api-readiness.py"))["request"]
def uid():return str(uuid.uuid4())


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path)
    prior=cli.add_mutually_exclusive_group(required=True)
    prior.add_argument("--prior",type=Path)
    prior.add_argument("--prior-bin-directory",type=Path)
    cli.add_argument("--prior-sha256")
    cli.add_argument("--usage-month",action="store_true")
    cli.add_argument("--usage-web",type=Path)
    cli.add_argument("--static-site",type=Path)
    cli.add_argument("--period-cap",action="store_true",help="Verify original-month reservations and concurrent budget ceilings")
    cli.add_argument("--close-budgets",action="store_true")
    cli.add_argument("--closure-web",type=Path)
    args=cli.parse_args()
    if args.closure_web and (not args.close_budgets or args.usage_web):cli.error("Select a closing budget browser fixture with --close-budgets")

    if args.period_cap:args.usage_month=True
    if args.usage_web and not args.usage_month or args.static_site and not (args.usage_web or args.closure_web):
        cli.error("The optional browser needs --usage-month and a Web source")
    if args.usage_web:
        web=args.usage_web.resolve(strict=True);site=(args.static_site or web/"apps/web/dist").resolve(strict=True)
        for local,source in [("team-governance.schema.json","json-schema/team-governance.schema.json"),("team-governance.openapi.json","openapi/team-governance.v1.json")]:
            assert (web/"docs/contracts"/local).read_bytes()==(ROOT/"contracts"/source).read_bytes()
    if bool(args.prior)!=bool(args.prior_sha256):cli.error("An original archive requires its SHA-256")
    private=args.environment.resolve(strict=True);config=private/"identity/user-config.json"
    origin=json.loads(config.read_bytes())["user_origin"]
    with ExitStack() as stack:
        previous=stack.enter_context(unpack_archive(args.prior,args.prior_sha256))/"bin" if args.prior else args.prior_bin_directory.resolve(strict=True)
        current=stack.enter_context(binaries(args.bin_directory))
        _,url=stack.enter_context(database(private/"database-url","orange_open_jobs_"))
        tmp=stack.enter_context(tempfile.TemporaryDirectory())
        db=urlsplit(url);pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),PGPASSWORD=unquote(db.password or ""),PGDATABASE=unquote(db.path[1:]),PGCONNECT_TIMEOUT="5")
        def sql(query):
            return subprocess.check_output([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-X","-w","-Atq","-v","ON_ERROR_STOP=1"],
                env=pg,input=query,text=True,timeout=20).strip()
        env=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(config),ORANGE_ENV="development",ORANGE_USER_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=tmp)
        a,b,c,team,node,profile=(uid() for _ in range(6))
        roots={o:uid() for o in (a,b,c,team)}
        def session(user):
            token,csrf=secrets.token_hex(32),secrets.token_hex(32)
            sql(f"""INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{uid()}','{user}','{csrf}',t,t+900,t+1800 FROM (SELECT EXTRACT(epoch FROM now())::bigint t) clock""")
            return {"Cookie":"__Host-orange-user="+token,"X-CSRF-Token":csrf,"Origin":origin,"Content-Type":"application/json"}
        def order(owner,price=7):
            inv,quote=uid(),uid()
            sql(f"""BEGIN;
                INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                  VALUES('{quote}','{owner}','{roots[owner]}','{inv}','{'a'*64}','quota-fixture',{price},now()+interval '1 hour');
                INSERT INTO quote_execution_plans(quote_id,target_node_id,execution_profile_id,request_projection_digest,job_deadline)
                  VALUES('{quote}','{node}','{profile}','{'a'*64}',now()+interval '1 hour');
                COMMIT;""")
            return (owner,uid(),dict(root_budget_id=roots[owner],invocation_id=inv,purpose="primary",quote_id=quote,request_projection_digest="a"*64))
        def submit(service,user,order):
            owner,key,body=order
            status,meta,raw=request(service,f"/api/v1/owners/{owner}/jobs","POST",{**user,"Idempotency-Key":key},body)
            data=json.loads(raw)
            assert meta["cache-control"]=="no-store" and status in (200,429),(status,data)
            if status==429:
                assert data["code"]=="OPEN_JOB_LIMIT" and data["retry_class"]=="backoff"
                assert meta["retry-after"]=="5" and meta["x-orange-retry-class"]=="backoff"
            return status,data
        def cancel(service,user,owner,job):
            code,_,raw=request(service,f"/api/v1/owners/{owner}/jobs/{job}/cancel","POST",{**user,"Idempotency-Key":uid()},{})
            data=json.loads(raw);assert code==200 and data["execution_state"]=="cancelled" and data["settlement_state"]=="settled",(code,data)
        def parallel(calls):
            with ThreadPoolExecutor(max_workers=2) as pool:return list(pool.map(lambda call:submit(*call),calls))
        def facts(owner):
            return json.loads(sql(f"""SELECT json_build_array(w.gift,w.reserved_gift,b.reserved,
                (SELECT count(*) FROM jobs WHERE owner_id=w.owner_id),
                (SELECT count(*) FROM ledger_transactions WHERE owner_id=w.owner_id),
                (SELECT count(*) FROM outbox WHERE owner_id=w.owner_id),
                (SELECT count(*) FROM idempotency WHERE owner_id=w.owner_id))
                FROM wallets w JOIN budget_roots b USING(owner_id) WHERE w.owner_id='{owner}'"""))
        def inventory():
            # Independent definition, with zero-count owners and submitters included.
            assert sql("""SELECT count(*) FROM job_admission_owners q WHERE open_jobs<>(SELECT count(*) FROM jobs j WHERE j.owner_id=q.owner_id
                AND (j.execution_state IN ('queued','running','cancelling') OR j.settlement_state='pending'))""")=="0"
            assert sql("""SELECT count(*) FROM job_admission_users q WHERE open_jobs<>(SELECT count(*) FROM jobs j WHERE j.submitting_user_id=q.user_id
                AND (j.execution_state IN ('queued','running','cancelling') OR j.settlement_state='pending'))""")=="0"
        envs=[]
        for name in ("prior","current-a","current-b"):
            storage=Path(tmp)/name;storage.mkdir(mode=0o700)
            envs.append(dict(env,ORANGE_ARTIFACT_ROOT=str(storage),ORANGE_METRICS_BIND="127.0.0.1:0"))
        old=stack.enter_context(listening(previous/"orange-user-api",envs[0],"User API"))
        assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="94"
        for owner in roots:
            sql(f"INSERT INTO owners(owner_id) VALUES('{owner}'); INSERT INTO wallets(owner_id,gift) VALUES('{owner}',10000);")
        for user in (a,b,c):sql(f"INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{user}','quota-fixture','{user}','{user}');")
        sql(f"""INSERT INTO organizations(organization_id,name) VALUES('{team}','Quota fixture');
            INSERT INTO memberships(organization_id,user_id,role) VALUES('{team}','{a}','member'),('{team}','{b}','member');
            INSERT INTO nodes(node_id,owner_id,environment,region_id,state) VALUES('{node}','{c}','dev','local','offline');
            WITH pin AS (INSERT INTO model_legacy_profile_pins(execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
                VALUES('{profile}','model-test','{'b'*64}','{'c'*64}') RETURNING execution_profile_id,model_version_id,model_sha256,execution_profile_digest)
              INSERT INTO reviewed_execution_profiles(execution_profile_id,model_version_id,model_sha256,execution_profile_digest) SELECT * FROM pin;""")
        for owner,root in roots.items():
            sql(f"INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{root}','{owner}','fixture',10000);")
        sql(f"INSERT INTO budget_user_grants(root_budget_id,user_id,can_submit) VALUES('{roots[team]}','{a}',true),('{roots[team]}','{b}',true);")
        hs={u:session(u) for u in (a,b,c)};alternate=session(a)
        historic=[order(team) for _ in range(3)]
        if args.usage_month:
            from organization_usage_month import MonthCase,original_dates
            original_dates(sql,historic)
        existing=[submit(old,hs[a],o)[1] for o in historic]
        if args.close_budgets:
            from budget_close_acceptance import BudgetCloseCase
            closing=BudgetCloseCase(sql,request,session,roots,order,(a,b,c))
            closing.seed_legacy(old)
        before=facts(team);assert before[:4]==[9979,21,21,3]
        with listening(current/"orange-user-api",envs[1],"User API") as api1,listening(current/"orange-user-api",envs[2],"User API") as api2:
            expected_schema=max(int(p.name.split("_",1)[0]) for p in (ROOT.parent/"services/control-plane/migrations").glob("*.sql"))
            assert expected_schema>=95 and sql("SELECT max(version) FROM _sqlx_migrations WHERE success")==str(expected_schema)
            assert sql("SELECT count(*) FROM _sqlx_migrations WHERE success AND version=95")=="1"
            inventory()
            if args.usage_month:
                month=MonthCase(api1,request,sql,team,hs[c],c,hs[b])
                if args.usage_web:month.browser(web,site,Path(tmp),session,period_caps=args.period_cap)
            assert facts(team)==before
            if args.period_cap:
                from organization_period_cap_acceptance import verify_caps
                verify_caps(sql,request,old,api1,api2,roots,session,order,cancel,facts,(a,b,c))
            sql(f"UPDATE job_admission_owners SET limit_override=1 WHERE owner_id='{team}'; UPDATE job_admission_users SET open_limit=2 WHERE user_id='{a}';")
            assert submit(api1,alternate,historic[0])==(200,existing[0])
            delayed=order(team,0)
            assert submit(api2,hs[b],delayed)[0]==429 and facts(team)==before
            old_code,_,raw=request(old,f"/api/v1/owners/{team}/jobs","POST",{**hs[b],"Idempotency-Key":delayed[1]},delayed[2])
            assert old_code==503 and json.loads(raw)["code"]=="SERVICE_UNAVAILABLE" and facts(team)==before
            for j in existing[:2]:cancel(api1,hs[a],team,j["job_id"])
            if args.usage_month:
                month.expect("2024-12",0,1,0,0);month.expect("2025-01",1,1,7,0)
            assert submit(api2,hs[b],delayed)[0]==429
            cancel(api1,hs[a],team,existing[2]["job_id"]);inventory()
            if args.usage_month:
                month.expect("2025-01",0,2,0,0);month.expect("2024-12",0,1,0,0)
                print(json.dumps(dict(reservation_utc_boundary=True,legacy_jobs=3,original_holds=21,closed_in_original_months=3,
                                      timezone_offset=True,missing_permission_denied=True,duplicates=0)),flush=True)
            other=order(team,0)
            old_facts=facts(team)
            calls=[(api1,hs[b],delayed),(api2,alternate,other)]
            pair=parallel(calls);assert sorted(x[0] for x in pair)==[200,429]
            winner=next(i for i,v in enumerate(pair) if v[0]==200);loser=1-winner
            assert facts(team)[:3]==old_facts[:3] and facts(team)[3]==old_facts[3]+1
            assert submit(*calls[winner])==pair[winner]
            snapshot=facts(team);assert submit(*calls[loser])[0]==429 and facts(team)==snapshot
            cancel(api1,calls[winner][1],team,pair[winner][1]["job_id"])
            retried=submit(*calls[loser]);assert retried[0]==200;cancel(api2,calls[loser][1],team,retried[1]["job_id"])
            inventory()
            sql(f"UPDATE job_admission_owners SET limit_override=8 WHERE owner_id='{team}'; UPDATE job_admission_users SET open_limit=1 WHERE user_id='{a}';")
            mixed=[(api1,hs[a],order(a)),(api2,alternate,order(team))]
            starts=[facts(a),facts(team)];responses=parallel(mixed)
            assert sorted(v[0] for v in responses)==[200,429]
            i=next(i for i,v in enumerate(responses) if v[0]==200)
            paying=mixed[i][2][0];waiting=mixed[1-i][2][0];job=responses[i][1]["job_id"]
            assert facts(waiting)==starts[1-i] and facts(paying)[2]==starts[i][2]+7
            assert submit(api2,hs[c],order(c))[0]==200
            # Simulate execution ending before an independent settlement transaction can close it.
            sql(f"UPDATE jobs SET execution_state='failed' WHERE job_id='{job}'")
            assert submit(*mixed[1-i])[0]==429 and facts(waiting)==starts[1-i]
            inventory()
            if args.usage_month:month.incomplete()
            if args.close_budgets:
                closing.start(api1,api2,old)
            # A pre-95 writer is fenced by SQLx migration compatibility at startup.
            out=subprocess.run([previous/"orange-user-api","--migrate-development"],env=env,capture_output=True,timeout=20)
            assert out.returncode!=0
        if args.close_budgets:
            with listening(current/"orange-user-api",envs[1],"User API") as restarted:
                closing.restarted(restarted)
                if args.closure_web:
                    web=args.closure_web.resolve(strict=True);site=(args.static_site or web/"apps/web/dist").resolve(strict=True)
                    for local,source in [("account.schema.json","json-schema/account.schema.json"),("account.openapi.json","openapi/account.v1.json")]:
                        assert (web/"docs/contracts"/local).read_bytes()==(ROOT/"contracts"/source).read_bytes()
                    closing.browser(web,site,restarted,session)
    print(json.dumps(dict(historical_schema=94,admission_schema=95,backfilled_open=3,original_held=21,
        owner_race_winners=1,user_race_winners=1,zero_cost_limited=True,pending_settlement_counts=True,
        replay_duplicated_holds=0,unrelated_buyer_admitted=True,live_old_overflow_denied=True,old_writer_refused=True)),flush=True)


if __name__=="__main__":main()
