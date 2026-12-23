#!/usr/bin/env python3
"""Exercise a legacy-to-fenced account and two real PostgreSQL writer logins in a private cluster."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time
from urllib.parse import urlencode

ROOT = Path(__file__).resolve().parents[1]
TARGET = "0108_owner_write_authority.sql"
ADMIN = "authority_fixture_dba"
OLD = "authority_original"
NEW = "authority_successor"
HOLD = "a"*64
ACTIVATE = "b"*64


def exercise(root, pg, previous, binaries, physical, user_config, inference, mtls, model_runtime, legacy_inference_upgrade, owner_market, observed_quote, market_upgrade=False):
    data = root/"data"
    env = dict(PATH=str(pg)+os.pathsep+os.defpath,LC_ALL="C",PGHOST=str(root),PGPORT="5432",
               PGUSER=ADMIN,PGDATABASE="postgres",PGCONNECT_TIMEOUT="4")
    psql = [pg/"psql","-X","-qwAt","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose","-f","-"]
    def run(args, **options):
        return subprocess.run(args,env=env,capture_output=True,text=True,timeout=options.pop("timeout",60),**options)
    def sql(q, user=ADMIN, refuse=None):
        r=run([*psql,"-U",user],input=q)
        if refuse:
            assert r.returncode and refuse in r.stderr,(refuse,r.stderr[:400])
        else:
            assert r.returncode==0,r.stderr[:600]
        return r.stdout.strip()
    def dsn(user):
        return f"postgresql://{user}@localhost/postgres?"+urlencode(dict(host=root,sslmode="disable"))
    def migrate(binary):
        r=subprocess.run([binary,"--migrate-development"],env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=dsn(ADMIN)),
                         text=True,capture_output=True,timeout=90)
        assert r.returncode==0,r.stderr[-400:]
    def start(q, user, label):
        p=subprocess.Popen([*psql,"-U",user],env=dict(env,PGAPPNAME=label),stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        p.stdin.write(q+"\n");p.stdin.close()
        return p
    def wait_for(q):
        deadline=time.monotonic()+12
        while time.monotonic()<deadline:
            if sql(q)=="t":return
            time.sleep(.05)
        raise RuntimeError("Timed out observing database lock")
    def wait_process(p, refusal=None):
        code=p.wait(timeout=12)
        err=p.stderr.read()
        if refusal:assert code and refusal in err,(code,err)
        else:assert code==0,err
        return p.stdout.read().strip()
    def hold(epoch,digest=HOLD):return f"SELECT orange_authority.hold('buyer',{epoch},'{digest}')"
    def activate(epoch,login,domain="us",policy=1,digest=ACTIVATE):
        return f"SELECT orange_authority.activate('buyer',{epoch},'{HOLD}','{domain}',{policy},'{login}','{digest}')"
    run([pg/"initdb","-D",data,"-U",ADMIN,"--encoding=UTF8","--no-locale","--auth-local=trust","--auth-host=reject"],check=True)
    children=[]
    try:
        run([pg/"pg_ctl","-D",data,"-w","-l",root/"pg.log","-o",f"-k {root} -p 5432 -c listen_addresses='' -c unix_socket_permissions=0700","start"],check=True)
        migrations=sorted((ROOT.parent/"services/control-plane/migrations").glob("*.sql"))
        assert TARGET in {m.name for m in migrations}
        if previous:migrate(previous)
        else:
            for migration in migrations:
                if migration.name>=TARGET:break
                sql("BEGIN;\n"+migration.read_text()+"\nCOMMIT;")
        sql(f"""CREATE ROLE {OLD} LOGIN; CREATE ROLE {NEW} LOGIN; CREATE ROLE authority_foreign LOGIN;
            INSERT INTO owners(owner_id) VALUES('buyer'),('legacy');
            INSERT INTO wallets(owner_id,gift) VALUES('buyer',15),('legacy',2);
            INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('author','local','subject','buyer');""")
        if market_upgrade=="income-keys":
            from provider_income_upgrade import verify
            return verify(sql,dsn,previous,binaries/"orange-user-api",migrate,OLD,NEW,user_config)
        if market_upgrade:
            from market_quote_upgrade import verify
            return verify(sql, root, dsn, previous, binaries/"orange-user-api", migrate, OLD, NEW, user_config, packaged=market_upgrade=="installed")
        if legacy_inference_upgrade:
            from inference_domain_upgrade import verify
            return verify(sql,start,wait_for,wait_process,children,root,dsn,previous,binaries/"orange-user-api",migrate,OLD,user_config)
        before=None
        if binaries:
            before=sql("SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE success ORDER BY version")
            assert len(before.splitlines())==107
            migrate(binaries/"orange-user-api")
            migration_sha384=hashlib.sha384((ROOT.parent/"services/control-plane/migrations"/TARGET).read_bytes()).hexdigest()
            assert sql("SELECT encode(checksum,'hex') FROM _sqlx_migrations WHERE version=108 AND success")==migration_sha384
            assert sql("SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=107 AND success ORDER BY version")==before
        else:
            for migration in migrations:
                if migration.name==TARGET or inference and migration.name>TARGET:
                    change="BEGIN;\n"+migration.read_text()+"\nCOMMIT;"
                    if migration.name=="0110_inference_processing_domains.sql":
                        # Keep an old gateway statement prepared on the same connection through the DDL.
                        query="""PREPARE legacy_input_peer(text,text) AS SELECT s.*,
                            coalesce((to_jsonb(s)->>'transcription_input_version')::int,0) AS negotiated_audio_input,
                            coalesce((to_jsonb(s)->>'transcription_output_version')::int,0) AS negotiated_audio_output,
                            floor(extract(epoch FROM expires_at))::bigint AS expires FROM worker_sessions s
                            WHERE certificate_sha256=$1 AND session_id=$2;"""
                        probe="EXECUTE legacy_input_peer(repeat('0',64),'not-registered');"
                        change=query+probe+"\n"+change+"\n"+probe+" DEALLOCATE legacy_input_peer;"
                    sql(change)
        sql(f"""GRANT USAGE,CREATE ON SCHEMA public TO {OLD},{NEW};
            GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO {OLD},{NEW},authority_foreign;
            GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO {OLD},{NEW},authority_foreign;""")
        assert sql("SELECT count(*) FROM orange_authority.bindings WHERE authority_epoch=0 AND state='legacy'")=="2"
        # Both pre-migration and newly registered accounts remain usable locally.
        sql("INSERT INTO owners(owner_id) VALUES('fresh'); INSERT INTO wallets(owner_id) VALUES('fresh')",OLD)
        sql("""WITH created AS (INSERT INTO owners(owner_id) VALUES('one-statement') RETURNING owner_id)
            INSERT INTO wallets(owner_id) SELECT owner_id FROM created""",OLD)
        regions=json.loads((ROOT/"config/service-regions.json").read_bytes())["regions"]
        sql('CREATE ROLE "Region-Writer" LOGIN; GRANT SELECT,UPDATE ON public.wallets TO "Region-Writer"')
        for region in regions:
            assert region in ("us","jp","cn","hk")
            owner="regional-"+region
            sql(f"""INSERT INTO owners(owner_id) VALUES('{owner}'); INSERT INTO wallets(owner_id) VALUES('{owner}');
                SELECT orange_authority.hold('{owner}',0,'{HOLD}');
                SELECT orange_authority.activate('{owner}',0,'{HOLD}','{region}',1,'Region-Writer','{ACTIVATE}');""")
            sql(f"UPDATE wallets SET gift=1 WHERE owner_id='{owner}'","Region-Writer")
        sql("UPDATE wallets SET gift=gift+1 WHERE owner_id='buyer'",OLD)
        # Hold a committed writer at its transaction boundary until the operator gets the row lock.
        # A separate private advisory lock provides a deterministic release signal.
        blocker=start("SELECT pg_advisory_lock(901); SELECT pg_sleep(120);",ADMIN,"test_release_signal")
        children.append(blocker)
        wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='test_release_signal' AND wait_event='PgSleep')")
        inflight=start("BEGIN; UPDATE wallets SET gift=gift+1 WHERE owner_id='buyer'; SELECT pg_advisory_xact_lock(901); COMMIT;",OLD,"test_inflight")
        children.append(inflight)
        wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='test_inflight' AND wait_event_type='Lock')")
        fence=start(hold(0)+";",ADMIN,"test_fence");children.append(fence)
        wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='test_fence' AND wait_event_type='Lock')")
        sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='test_release_signal'")
        wait_process(inflight);assert wait_process(fence)=="0"
        assert sql(hold(0))=="0"
        sql(hold(0,"c"*64),refuse="OA071")
        sql("UPDATE wallets SET gift=0 WHERE owner_id='buyer'",OLD,refuse="OA070")
        sql("UPDATE wallets SET gift=gift+1 WHERE owner_id='legacy'",OLD)
        # The parent owns a different ledger transaction. Both postings balance,
        # yet the credit would bypass the receiver's fence if only the parent were checked.
        sql("""BEGIN; INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('foreign-post','foreign-post','legacy');
            INSERT INTO ledger_entries VALUES('foreign-post','legacy:gift:available',-1),('foreign-post','buyer:earned:pending',1);
            COMMIT;""",OLD,refuse="OA070")
        assert sql("SELECT count(*) FROM ledger_transactions WHERE transaction_id='foreign-post'")=="0"
        assert sql("SELECT gift FROM wallets WHERE owner_id='buyer'")=="17"
        sql(activate(0,ADMIN),refuse="OA071")
        sql("GRANT TRUNCATE ON public.wallets TO authority_foreign")
        sql(activate(0,"authority_foreign"),refuse="OA071")
        sql("REVOKE TRUNCATE ON public.wallets FROM authority_foreign")
        sql("GRANT UPDATE ON orange_authority.bindings TO authority_foreign")
        sql(activate(0,"authority_foreign"),refuse="OA071")
        sql("REVOKE UPDATE ON orange_authority.bindings FROM authority_foreign")
        sql(activate(0,OLD,"unknown"),refuse="22023")
        has_income_keys=sql("SELECT to_regclass('public.provider_income_keys') IS NOT NULL")=="t"
        if has_income_keys:
            for unsafe in ("TRIGGER","TRUNCATE"):
                sql(f"GRANT {unsafe} ON public.provider_income_keys TO {OLD}")
                sql(activate(0,OLD),refuse="OA071")
                sql(f"REVOKE {unsafe} ON public.provider_income_keys FROM {OLD}")
        assert sql(activate(0,OLD))==sql(activate(0,OLD))=="1"
        sql(activate(0,OLD,digest="e"*64),refuse="OA071")
        sql("INSERT INTO owners(owner_id) VALUES('buyer') ON CONFLICT (owner_id) DO NOTHING",OLD)
        assert sql("SELECT state,authority_epoch FROM orange_authority.bindings WHERE owner_id='buyer'")=="active|1"
        sql("UPDATE wallets SET gift=gift+1 WHERE owner_id='buyer'","authority_foreign",refuse="OA070")
        sql(f"GRANT {OLD} TO authority_foreign")
        sql(f"SET ROLE {OLD}; UPDATE wallets SET gift=0 WHERE owner_id='buyer'","authority_foreign",refuse="OA070")
        sql(hold(1),OLD,refuse="42501")
        sql("UPDATE orange_authority.bindings SET state='legacy' WHERE owner_id='buyer'",OLD,refuse="42501")
        sql("""INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('root','buyer','scope',10);
            INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                VALUES('quote','buyer','root','inv',repeat('b',64),'price',2,now()+interval '1 hour'),
                      ('unused-quote','buyer','root','next-inv',repeat('b',64),'price',2,now()+interval '1 hour');""",OLD)
        if binaries:
            from owner_authority_http_fixture import JobClient
            client=JobClient(root,binaries/"orange-api",dsn)
            start_facts=sql("SELECT gift,reserved_gift,(SELECT count(*) FROM jobs),(SELECT count(*) FROM ledger_transactions) FROM wallets WHERE owner_id='buyer'")
            with client.as_login(NEW) as url:
                client.refused(client.submit(url,503))
            assert sql("SELECT gift,reserved_gift,(SELECT count(*) FROM jobs),(SELECT count(*) FROM ledger_transactions) FROM wallets WHERE owner_id='buyer'")==start_facts
            with client.as_login(OLD) as url:
                receipt=client.submit(url,200)
                assert client.submit(url,200)==receipt
            job=receipt["job_id"]
            assert sql("SELECT gift,reserved_gift FROM wallets WHERE owner_id='buyer'")=="15|2"
        else:
            job="fixture-job"
            sql("""INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased)
                   VALUES('fixture-job','buyer','root','inv','primary','quote',repeat('b',64),'queued',2,2,0,0);""",OLD)
        # Snapshot is pinned before fencing, but the old login cannot revive that snapshot's writer.
        blocker2=start("SELECT pg_advisory_lock(902); SELECT pg_sleep(120);",ADMIN,"test_snapshot_signal")
        children.append(blocker2)
        wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='test_snapshot_signal' AND wait_event='PgSleep')")
        stale=start("BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT gift FROM wallets WHERE owner_id='buyer'; SELECT pg_advisory_xact_lock(902); UPDATE wallets SET gift=0 WHERE owner_id='buyer'; COMMIT;",OLD,"test_stale")
        children.append(stale)
        wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='test_stale' AND wait_event_type='Lock')")
        assert sql(hold(1))=="1"
        sql(activate(1,OLD),refuse="OA071")
        sql(activate(1,NEW,"jp"),refuse="OA071")
        assert sql(activate(1,NEW,policy=2))=="2"
        sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='test_snapshot_signal'")
        wait_process(stale,"40001")
        sql("UPDATE wallets SET gift=0 WHERE owner_id='buyer'",OLD,refuse="OA070")
        sql("UPDATE wallets SET gift=gift+1 WHERE owner_id='buyer'",NEW)
        assert sql("SELECT o.authority_epoch,t.home_domain,t.policy_version FROM orange_authority.job_origins o JOIN orange_authority.transitions t USING(owner_id,authority_epoch,action) WHERE o.job_id='"+job+"'")=="1|us|1"
        sql("UPDATE orange_authority.job_origins SET authority_epoch=2 WHERE job_id='"+job+"'",refuse="immutable")
        assert sql("SELECT count(*) FROM orange_authority.transitions WHERE owner_id='buyer'")=="4"
        if binaries:
            with client.as_login(OLD) as url:
                client.refused(client.cancel(url,job,503))
            assert sql("SELECT reserved_gift FROM wallets WHERE owner_id='buyer'")=="2"
            with client.as_login(NEW) as url:
                assert client.submit(url,200)==receipt
                cancelled=client.cancel(url,job,200)
                assert cancelled["execution_state"]=="cancelled" and client.cancel(url,job,200)==cancelled
            assert sql("SELECT gift,reserved_gift FROM wallets WHERE owner_id='buyer'")=="18|0"
            assert sql("SELECT count(*) FROM ledger_transactions WHERE business_key IN ('reserve:'||'"+job+"','release:'||'"+job+"')")=="2"
        old_quote_sql="""INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased)
                    VALUES('old-quote-job','buyer','root','next-inv','primary','unused-quote',repeat('b',64),'queued',2,2,0,0)"""
        sql(old_quote_sql,NEW,refuse="OA072")
        assert sql("SELECT count(*) FROM jobs WHERE job_id='old-quote-job'")=="0"
        if binaries:
            with client.as_login(NEW) as url:
                response=client.request(url,"/api/v1/jobs","unused-quote-key",dict(root_budget_id="root",invocation_id="next-inv",purpose="primary",
                    quote_id="unused-quote",request_projection_digest="b"*64),409)
                assert response["code"]=="QUOTE_AUTHORITY_CHANGED" and response["retry_class"]=="requote"
            assert sql("SELECT gift,reserved_gift,(SELECT count(*) FROM idempotency WHERE key='unused-quote-key') FROM wallets WHERE owner_id='buyer'")=="18|0|0"
        # Even new, balanced entries in an existing transaction cannot pass an old writer.
        sql("INSERT INTO ledger_transactions(transaction_id,business_key,owner_id) VALUES('posting-fence','posting-fence','buyer')",NEW)
        sql("INSERT INTO ledger_entries VALUES('posting-fence','fixture-left',-1),('posting-fence','fixture-right',1)",OLD,refuse="OA070")
        assert sql("SELECT count(*) FROM ledger_entries WHERE transaction_id='posting-fence'")=="0"
        # A fenced account can still retain a protective key-withdrawal tombstone.
        if has_income_keys:
            grant="""INSERT INTO public.provider_income_keys(user_id,key_id,owner_id,label,scope,ttl_seconds,verifier,created_unix,expires_unix)
                SELECT 'author','10000000-0000-4000-8000-000000000001','buyer','proof','earnings:read',300,repeat('f',64),t,t+300
                FROM (SELECT floor(extract(epoch FROM now()))::bigint t)x"""
            sql(grant,OLD,refuse="OA070")
            sql(grant,NEW)
            sql("UPDATE public.provider_income_keys SET revoked_unix=floor(extract(epoch FROM now())) WHERE owner_id='buyer'",OLD)
        sql(hold(2))
        sql("""INSERT INTO personal_automation_keys(user_id,key_id,owner_id,revoked_unix)
              VALUES('author','00000000-0000-4000-8000-000000000001','buyer',1);""",NEW)
        sql("""INSERT INTO personal_automation_keys(user_id,key_id,owner_id,scope,ttl_seconds,verifier,label)
              VALUES('author','00000000-0000-4000-8000-000000000002','buyer','wallet:read',60,repeat('b',64),'fixture');""",NEW,refuse="OA070")
        report=dict(previous_migrations=107,backfilled_accounts=2,epochs=[1,2],job_origin_epoch=1,
                    real_job_http=bool(binaries),prior_quote_new_job_refused="OA072",fence_waited_for_transaction=True,stale_snapshot_refusal="40001",
                    other_login_refused="OA070",changed_role_refused=True,legacy_unaffected=True,withdrawal_retained=True)
        report.update(allowed_home_domains=regions,cross_owner_posting_rolled_back=True,role_with_truncate_denied=True)
        if binaries:
            report["migration_sha384"]=migration_sha384
            report["current_programs"]={}
            for name in ("orange-user-api","orange-api"):
                with (binaries/name).open("rb") as reader:
                    report["current_programs"][name]=hashlib.file_digest(reader,"sha256").hexdigest()
        if inference:
            if binaries:
                expected=hashlib.sha384((ROOT.parent/"services/control-plane/migrations/0110_inference_processing_domains.sql").read_bytes()).hexdigest()
                assert sql("SELECT encode(checksum,'hex') FROM _sqlx_migrations WHERE version=110 AND success")==expected
            if observed_quote:
                revision=ROOT.parent/"services/control-plane/migrations/0111_observed_market_authority.sql"
                assert sql("SELECT encode(checksum,'hex') FROM _sqlx_migrations WHERE version=111 AND success")==hashlib.sha384(revision.read_bytes()).hexdigest()
                sql("CREATE ROLE read_only_observation LOGIN; GRANT SELECT ON public.owner_route_bindings TO read_only_observation")
                sql("SELECT public.orange_require_market_observation('legacy','{}'::jsonb)","read_only_observation",refuse="42501")
            from inference_processing_domain_fixture import verify
            def revoke_during_read(check, withdraw):
                signal=start("SELECT pg_advisory_lock(903); SELECT pg_sleep(120);",ADMIN,"inference_signal")
                children.append(signal)
                wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='inference_signal' AND wait_event='PgSleep')")
                reader=start("BEGIN; "+check+"; SELECT pg_advisory_xact_lock(903); COMMIT;",OLD,"inference_reader")
                children.append(reader)
                wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='inference_reader' AND wait_event_type='Lock')")
                withdrawal=start(withdraw+";",ADMIN,"inference_withdraw")
                children.append(withdrawal)
                wait_for("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE application_name='inference_withdraw' AND wait_event_type='Lock')")
                sql("SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='inference_signal'")
                assert wait_process(reader).splitlines()[0]=="t"
                wait_process(withdrawal)
            report["inference_processing_domains"]=verify(sql,OLD,revoke_during_read)
            if user_config:
                from inference_processing_domain_fixture import verify_authenticated_submission
                report["routed_user_api"]=verify_authenticated_submission(sql,OLD,binaries/"orange-user-api",dsn,user_config,root)
            if mtls:
                import sys
                worker_env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","PG"))}
                worker_env.update(ORANGE_TEST_DATABASE_URL=dsn(ADMIN),ORANGE_INFERENCE_WRITER_DATABASE_URL=dsn(OLD),
                                  ORANGE_INFERENCE_DOMAIN_TEST="1",CARGO_NET_OFFLINE="true",CARGO_BUILD_JOBS="1")
                proc=subprocess.run([sys.executable,ROOT/"scripts/check-worker-session.py"],cwd=ROOT,env=worker_env,check=False,
                                    text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=1800)
                print(proc.stdout,flush=True);proc.check_returncode()
                assert "processing_domains::reviewed_recipient_is_rechecked_before_original_or_duplicate_start_grant ... ok" in proc.stdout
                report["mtls_start_and_replay_refused"]=True
        if model_runtime:
            import sys
            from local_test_model_memory import weight_slot
            model=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
            assert model["sha256"]=="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db"
            weight=model_runtime/(model["sha256"]+".gguf")
            native={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","PG","STRIPE_"))}
            native.update(ORANGE_TEST_DATABASE_URL=dsn(ADMIN),ORANGE_INFERENCE_WRITER_DATABASE_URL=dsn(OLD),ORANGE_INFERENCE_PRICING_TEST="1",
                          ORANGE_WORKER_ARTIFACT_DOWNLOAD_ORIGIN="http://127.0.0.1:1",ORANGE_TEST_MODEL_RUNTIME_ROOT=str(model_runtime),ORANGE_TEST_USER_CONFIG_FILE=str(user_config),CARGO_NET_OFFLINE="true",CARGO_BUILD_JOBS="1")
            if owner_market:native["ORANGE_OWNER_MARKET_TEST"]="1"
            if observed_quote:native["ORANGE_OBSERVED_MARKET_QUOTE_TEST"]="1"
            with weight_slot(weight,model):
                case=subprocess.run([sys.executable,ROOT/"scripts/check-real-worker.py"],cwd=ROOT,env=native,text=True,
                        stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=1800)
            print(case.stdout,flush=True);case.check_returncode()
            expected=("scoped_market_uses_team_domains_and_rechecks_membership_without_reserving_funds" if owner_market
                      else "authenticated_capacity_and_metered_quote_require_the_same_approved_site")
            if observed_quote:expected="observed_market_quote_rechecks_after_metering_and_recovers_original_receipt"
            assert expected+" ... ok" in case.stdout
            report["observed_quote_model_sha256" if observed_quote else "owner_market_fixture_model_sha256" if owner_market else "real_metered_quote_model_sha256"]=model["sha256"]
        if user_config:
            route_sha=hashlib.sha384((ROOT.parent/"services/control-plane/migrations/0109_owner_route_discovery.sql").read_bytes()).hexdigest()
            assert sql("SELECT encode(checksum,'hex') FROM _sqlx_migrations WHERE version=109 AND success")==route_sha
            from owner_route_http_fixture import qualify
            report["public_discovery"]=qualify(sql,binaries/"orange-user-api",dsn,OLD,NEW,user_config)
        if physical:
            from owner_authority_physical import promote
            report["physical_cutover"]=promote(root,pg,data,env,sql,job,binaries/"orange-api" if binaries else None)
        return report
    except Exception:
        # Show the database's last error classes, never the SQL text or connection URL.
        diagnostics=(root/"pg.log").read_text(errors="replace") if (root/"pg.log").exists() else ""
        print("Recent private-cluster errors:",[line.partition("ERROR:")[2][:110] for line in diagnostics.splitlines() if "ERROR:" in line][-5:],flush=True)
        raise
    finally:
        for p in children:
            if p.poll() is None:p.terminate()
            p.wait(timeout=10)
        if (data/"postmaster.pid").exists():run([pg/"pg_ctl","-D",data,"-w","-m","fast","stop"],check=True)


if __name__=="__main__":
    parser=argparse.ArgumentParser()
    parser.add_argument("--pg-bin",type=Path)
    parser.add_argument("--inference-domains",action="store_true",help="Verify public recipient domain, site evidence and revocation barriers")
    parser.add_argument("--pricing-model-runtime",type=Path,help="Verify public pricing with only the fixed 0.5B CPU model")
    market_case=parser.add_mutually_exclusive_group()
    market_case.add_argument("--observed-market-quote",action="store_true",help="Verify a policy change between price observation, metering and commit")
    market_case.add_argument("--owner-market",action="store_true",help="Verify personal and team market scopes with the pinned pricing fixture")
    parser.add_argument("--inference-mtls",action="store_true",help="Also exercise before/after start withdrawal with an actual mTLS gateway and fixture Worker ACK")
    market_case.add_argument("--income-key-upgrade",dest="market_quote_upgrade",action="store_const",const="income-keys",help="Verify old account credentials while the new provider key registry is active")
    market_case.add_argument("--installed-market-quote-upgrade", dest="market_quote_upgrade", action="store_const", const="installed", help="Also launch the candidate via its verified distribution role manifest")
    market_case.add_argument("--market-quote-upgrade", action="store_const", const="native", help="Exercise the 110 to 111 upgrade with overlapping old and new authenticated User API processes")
    parser.add_argument("--legacy-inference-upgrade",action="store_true",help="Verify existing 108 Job and Worker state through an actual API schema upgrade")
    parser.add_argument("--physical",action="store_true",help="Also fence and promote a private physical standby")
    parser.add_argument("--prior-platform",type=Path)
    parser.add_argument("--prior-sha256")
    parser.add_argument("--bin-dir",type=Path)
    parser.add_argument("--user-config",type=Path,help="Verify tenant-scoped route discovery using the local development issuer")
    args=parser.parse_args()
    if any((args.prior_platform,args.prior_sha256,args.bin_dir)) and not all((args.prior_platform,args.prior_sha256,args.bin_dir)):
        parser.error("Select all three prior archive, digest and current binary options")
    if (args.owner_market or args.observed_market_quote) and not args.pricing_model_runtime:parser.error("--owner-market needs the fixed pricing model fixture")
    if args.market_quote_upgrade and (not args.user_config or not args.bin_dir):
        parser.error("--market-quote-upgrade requires prior and current programs and a user identity configuration")
    if args.legacy_inference_upgrade and not args.user_config:parser.error("--legacy-inference-upgrade needs the local issuer and both versions")
    if args.pricing_model_runtime and not args.user_config:parser.error("--pricing-model-runtime needs an installed binary and local user identity config")
    if args.inference_mtls and not args.bin_dir:parser.error("--inference-mtls requires a native build with applied SQLx migrations")
    if args.user_config and not args.bin_dir:parser.error("--user-config requires a native User API build")
    with contextlib.ExitStack() as stack:
        root=Path(stack.enter_context(tempfile.TemporaryDirectory(prefix="oa-auth-",dir="/tmp"))).resolve()
        prior=None
        if args.prior_platform:
            from verified_platform_archive import unpack_archive
            prior=stack.enter_context(unpack_archive(args.prior_platform,args.prior_sha256))/"bin/orange-user-api"
        pg=args.pg_bin or Path(subprocess.check_output(["pg_config","--bindir"],text=True).strip())
        print(json.dumps(exercise(root,pg,prior,args.bin_dir,args.physical,args.user_config,bool(args.inference_domains or args.inference_mtls or args.pricing_model_runtime),args.inference_mtls,args.pricing_model_runtime,args.legacy_inference_upgrade,args.owner_market,args.observed_market_quote,args.market_quote_upgrade)),flush=True)
