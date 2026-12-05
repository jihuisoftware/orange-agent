"""Qualify an already-fenced owner on two physical PostgreSQL timelines on one host."""
import json
from pathlib import Path
import sys
import subprocess
import time
from urllib.parse import urlencode


def promote(root, pg, original, env, original_sql, release_job, binary):
    replica = root/"replica"
    socket = root/"replica-socket"
    socket.mkdir(mode=0o700)
    account = "authority_recovered"
    target_env = dict(env, PGHOST=str(socket))
    def command(args, **options):
        return subprocess.run(args, env=options.pop("env",env),text=True,capture_output=True,timeout=options.pop("timeout",60),**options)
    def sql(query, user="authority_fixture_dba", refused=None):
        p=command([pg/"psql","-X","-qwAt","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose","-U",user,"-f","-"],
                  env=target_env,input=query)
        if refused:assert p.returncode and refused in p.stderr,(refused,p.stderr[:400])
        else:assert p.returncode==0,p.stderr[:600]
        return p.stdout.strip()

    facts="""SELECT json_build_object('state',b.state,'epoch',b.authority_epoch,'domain',b.home_domain,
        'policy',b.policy_version,'hold',b.hold_digest,'gift',w.gift,'held',w.reserved_gift,
        'events',(SELECT count(*) FROM orange_authority.transitions WHERE owner_id=b.owner_id),
        'job_origin',(SELECT authority_epoch FROM orange_authority.job_origins WHERE job_id='%s'),
        'revocations',(SELECT count(*) FROM public.personal_automation_keys WHERE owner_id=b.owner_id AND revoked_unix IS NOT NULL))
        FROM orange_authority.bindings b JOIN public.wallets w USING(owner_id) WHERE owner_id='buyer'""" % release_job
    has_income=original_sql("SELECT to_regclass('public.provider_income_keys') IS NOT NULL")=="t"
    if has_income:
        # Match the complete credential state without printing IDs, verifiers, or labels.
        field="""'income_key_digest',(SELECT encode(sha256(convert_to(string_agg(to_jsonb(k)::text,E'\n' ORDER BY key_id),'UTF8')),'hex')
                  FROM public.provider_income_keys k WHERE k.owner_id=b.owner_id),"""
        facts=facts.replace("'revocations',",field+"'revocations',")
    expected=json.loads(original_sql(facts))
    assert expected["state"]=="fenced" and expected["epoch"]==2 and expected["revocations"]==1 and expected["job_origin"]==1
    original_sql(f"""CREATE ROLE {account} NOLOGIN;
        GRANT USAGE,CREATE ON SCHEMA public TO {account};
        GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO {account};
        GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO {account};""")
    key_view=original_sql("SELECT to_regclass('public.personal_key_recovery_facts') IS NOT NULL")=="t"
    if key_view:
        original_sql("""CREATE ROLE key_snapshot_reader LOGIN;
                     GRANT SELECT ON public.personal_key_recovery_facts TO key_snapshot_reader;
                     GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO key_snapshot_reader;""")
        assert original_sql("SELECT has_table_privilege(session_user,'public.provider_income_keys','SELECT') OR has_table_privilege(session_user,'public.personal_automation_keys','SELECT')","key_snapshot_reader")=="f"
        original_sql("INSERT INTO public.provider_income_keys(user_id,key_id,owner_id,revoked_unix) VALUES('author','10000000-0000-4000-8000-000000000002','buyer',1)")
        operator=Path(__file__).resolve().parents[1]/"distribution/platform/reconcile-wallets.py"
        def witness(sock,*mode,expected=0):
            result=command([sys.executable,"-I",operator,"--socket-dir",sock,"--database","postgres","--user","key_snapshot_reader",*mode])
            assert result.returncode==expected,(result.returncode,result.stderr)
            return json.loads(result.stdout)
        reference=root/"source-key-witness.json"
        captured=witness(root,"--capture-personal-key-witness")
        assert captured["format"]=="orange-postgres-personal-key-witness.v1"
        reference.write_text(json.dumps(captured))
    try:
        command([pg/"pg_basebackup","-D",replica,"-X","stream","-R","--checkpoint=fast"],check=True,timeout=120)
        command([pg/"pg_ctl","-D",replica,"-w","-l",root/"replica.log","-o",
                 f"-k {socket} -p 5432 -c listen_addresses='' -c unix_socket_permissions=0700","start"],check=True)
        original_sql("ALTER ROLE authority_original NOLOGIN; ALTER ROLE authority_successor NOLOGIN")
        fence=original_sql("SELECT pg_current_wal_flush_lsn()")
        deadline=time.monotonic()+30
        while sql(f"SELECT pg_is_in_recovery() AND pg_last_wal_replay_lsn()>='{fence}'::pg_lsn")!="t":
            if time.monotonic()>deadline:raise RuntimeError("Standby did not reach source fence")
            time.sleep(.1)
        assert json.loads(sql(facts))==expected
        sql("UPDATE wallets SET gift=gift+1 WHERE owner_id='buyer'",refused="25006")
        command([pg/"pg_ctl","-D",original,"-m","fast","-w","stop"],check=True)
        (original/"standby.signal").touch(exist_ok=False)
        with (original/"postgresql.auto.conf").open("a") as f:
            f.write("\nprimary_conninfo='host="+str(root/"disconnected")+" port=5432'\n")
        command([pg/"pg_ctl","-D",original,"-w","-l",root/"pg.log","-o",
                 f"-k {root} -p 5432 -c listen_addresses='' -c unix_socket_permissions=0700","start"],check=True)
        assert original_sql("SELECT pg_is_in_recovery()")=="t"
        original_sql("UPDATE wallets SET gift=gift+1 WHERE owner_id='buyer'",refuse="25006")
        assert sql("SELECT pg_promote(true,20)")=="t" and sql("SELECT pg_is_in_recovery()")=="f"
        assert json.loads(sql(facts))==expected
        if key_view:
            baseline=witness(socket,"--compare-personal-key-witness",reference)
            assert baseline["same_database"] and baseline["reached_source_lsn"] and baseline["changed_tables"]==[]
        def admit(hold):
            return f"""BEGIN; ALTER ROLE {account} LOGIN;
                SELECT orange_authority.activate('buyer',2,'{hold}','us',3,'{account}',repeat('d',64)); COMMIT;"""
        sql(admit("f"*64),refused="OA071")
        sql("SELECT 1",account,refused="not permitted to log in")
        assert sql(admit(expected["hold"]))=="3"
        sql("SELECT 1","authority_successor",refused="not permitted to log in")
        original_sql("SELECT 1",account,refuse="not permitted to log in")
        sql("""INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
            VALUES('post-promotion','buyer','root','post-inv',repeat('b',64),'price',2,now()+interval '1 hour')""",account)
        if binary:
            from owner_authority_http_fixture import JobClient
            client_dir=root/"client-on-successor";client_dir.mkdir(mode=0o700)
            def dsn(role):return f"postgresql://{role}@localhost/postgres?"+urlencode(dict(host=socket,sslmode="disable"))
            client=JobClient(client_dir,binary,dsn)
            with client.as_login(account) as url:
                request=dict(root_budget_id="root",invocation_id="post-inv",purpose="primary",quote_id="post-promotion",request_projection_digest="b"*64)
                receipt=client.request(url,"/api/v1/jobs","new-writer-submit",request,200)
                assert client.request(url,"/api/v1/jobs","new-writer-submit",request,200)==receipt
                job=receipt["job_id"]
                assert sql("SELECT authority_epoch FROM orange_authority.job_origins WHERE job_id='"+job+"'")=="3"
                conflict=client.cancel(url,job,409,key="cancel-"+release_job)
                assert conflict["code"]=="IDEMPOTENCY_CONFLICT"
                assert sql("SELECT reserved_gift FROM wallets WHERE owner_id='buyer'")=="2"
                cancelled=client.cancel(url,job,200)
                assert cancelled["execution_state"]=="cancelled" and client.cancel(url,job,200)==cancelled
        else:sql("UPDATE wallets SET gift=gift+1 WHERE owner_id='buyer'",account)
        current=json.loads(sql(facts))
        assert current["epoch"]==3 and current["job_origin"]==1 and current["revocations"]==1
        if has_income:
            assert len(expected["income_key_digest"])==64 and current["income_key_digest"]==expected["income_key_digest"]
            sql("UPDATE public.provider_income_keys SET revoked_unix=NULL WHERE owner_id='buyer'",account,refused="P0001")
            assert json.loads(sql(facts))==current
        if binary:assert current["gift"]==expected["gift"] and current["held"]==expected["held"]
        assert json.loads(original_sql(facts))==expected
        if key_view:
            # Move only account state, with exactly the same key records. This must invalidate the witness.
            sql("UPDATE users SET active=false WHERE user_id='author'",account)
            changed=witness(socket,"--compare-personal-key-witness",reference,expected=2)
            assert changed["changed_tables"]==["personal_key_recovery_facts"]
            after=witness(socket,"--capture-personal-key-witness")
            assert after["tables"]["personal_key_recovery_facts"]["rows"]==captured["tables"]["personal_key_recovery_facts"]["rows"]
        sql("CHECKPOINT")
        prior=int(original_sql("SELECT timeline_id FROM pg_control_checkpoint()"))
        next_timeline=int(sql("SELECT timeline_id FROM pg_control_checkpoint()"))
        assert next_timeline>prior
        return dict(credential_witness_equal_count_change_refused=key_view,provider_key_state_verified=has_income,source_lsn=fence,timelines=[prior,next_timeline],old_storage_read_only=True,wrong_hold_rolled_back_login=True,
                    epochs=[2,3],prior_job_origin=1,revocation_preserved=True,fresh_http_job_deduplicated=bool(binary),cross_job_cancel_key_rejected=bool(binary),physical_hosts=1)
    finally:
        if (replica/"postmaster.pid").exists():
            command([pg/"pg_ctl","-D",replica,"-m","fast","-w","stop"],check=True)
