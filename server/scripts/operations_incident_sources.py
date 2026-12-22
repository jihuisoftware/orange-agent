"""Exercise the original service entry points in the disposable database observed by the alert rules."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from urllib.parse import urlsplit, unquote

from owned_postgres import database
from platform_package_smoke import listening
from operations_scrape import address
from operations_alert_drill import drill
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]


def run(program, monitoring, api_binaries, private):
    from http.client import HTTPConnection
    def request(origin,path):
        target=urlsplit(origin)
        conn=HTTPConnection(target.hostname,target.port,timeout=10)
        try:
            conn.request("GET",path)
            response=conn.getresponse()
            return response.status,dict(response.getheaders()),response.read(65537)
        finally:conn.close()

    with database(private/"database-url","orange_ops_incident_") as (name,url), binaries(api_binaries) as services:
        target=urlsplit(url)
        assert name.startswith("orange_ops_incident_") and target.path=="/"+name and target.hostname in ("127.0.0.1","localhost","::1")
        psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_","PG"))}
        env.update(PGHOST=target.hostname,PGPORT=str(target.port or 5432),PGUSER=unquote(target.username or ""),
                   PGPASSWORD=unquote(target.password or ""),PGCONNECT_TIMEOUT="5")
        def sql(query,admin=False):
            return subprocess.check_output([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],input=query,text=True,
                                          env=dict(env,PGDATABASE="postgres" if admin else name),timeout=15).strip()
        def set_available(available):
            sql(f'ALTER DATABASE "{name}" ALLOW_CONNECTIONS '+("true" if available else "false"),True)
            if not available:sql(f"SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname='{name}'",True)
        observer=address()
        cfg=private/"identity/admin-config.json"
        admin={"PATH":os.defpath,"ORANGE_ENV":"development","ORANGE_ADMIN_CONFIG_FILE":str(cfg),
               "ORANGE_ADMIN_BIND":"127.0.0.1:0","ORANGE_METRICS_BIND":observer,"DATABASE_URL":url}
        rustup=shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup"
        cargo=Path(subprocess.check_output([rustup,"which","cargo"],cwd=ROOT,text=True).strip())
        test_env=dict(env,ORANGE_TEST_DATABASE_URL=url,ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
                      ORANGE_TEST_OIDC_CONFIG_FILE=str(cfg),ORANGE_INCIDENT_SOURCE_DRILL="1",CARGO_NET_OFFLINE="true",
                      PATH=str(cargo.parent)+os.pathsep+env.get("PATH",""))
        def checked(cmd,case):
            result=subprocess.run(cmd,cwd=ROOT,env=test_env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=900)
            if result.returncode or case+" ... ok" not in result.stdout or "test result: ok. 1 passed; 0 failed" not in result.stdout:
                print(result.stdout[-4500:],flush=True)
                raise RuntimeError("Incident source did not pass "+case)
            print(json.dumps({"actual_injection_case":case}),flush=True)

        with listening(services/"orange-admin-api",admin,"Admin API"):
            assert sql("SELECT count(*) FROM reconciliation_cases")=="0"
            case="bounded_merchant_scan_survives_lost_claim_partial_failure_and_overlapping_days"
            checked([cargo,"test","--offline","--locked","-p","orange-control-plane","--features","integration-tests",
                     "--test","merchant_statement",case,"--","--exact"],case)
            case="execution_cases::execution_lost_start_reply_and_reconnect_never_replay_or_release"
            checked([sys.executable,"scripts/check-worker-session.py"],case)
            def facts():
                return json.loads(sql("""SELECT json_build_object(
                    'unknown', (SELECT count(*) FROM worker_execution_attempts a JOIN jobs j USING(job_id)
                                WHERE a.state='unknown' AND j.execution_state='running' AND j.charge IS NULL AND j.settlement_state='pending'),
                    'start_grants', (SELECT count(*) FROM worker_execution_events WHERE kind='start.granted'),
                    'due', (SELECT count(*) FROM test_stripe_work w JOIN test_stripe_inbox i USING(merchant_id,event_id)
                            WHERE w.event_id='evt_orange_incident_drill' AND w.result IS NULL AND w.next_attempt<=now()),
                    'amount_cases', (SELECT count(*) FROM test_statement_issues i JOIN reconciliation_cases c USING(case_id)
                                     WHERE i.kind='amount_mismatch' AND c.environment='dev' AND c.state='open'),
                    'ledger_rows', (SELECT count(*) FROM ledger_transactions),
                    'paid_jobs', (SELECT count(*) FROM jobs WHERE charge>0))"""))
            before=facts()
            assert all(before[k]==1 for k in ("unknown","start_grants","due","amount_cases")) and before["paid_jobs"]==0
            forbidden=sql("""SELECT key FROM (
                SELECT job_id AS key FROM jobs UNION SELECT node_id FROM nodes UNION SELECT case_id FROM reconciliation_cases
                UNION SELECT issue_key FROM test_statement_issues UNION SELECT event_id FROM test_stripe_inbox) AS keys""").splitlines()
            assert forbidden and all(forbidden)
            drill(program,monitoring,request,"http://"+observer,set_available,None,forbidden)
            assert facts()==before
            print(json.dumps({"incident_facts":before,"same_after_recovery":True}),flush=True)
