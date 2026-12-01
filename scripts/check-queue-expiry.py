#!/usr/bin/env python3
"""Actual queue-only deadline finalization, with separate resource authority."""
import os
import re
from pathlib import Path
import subprocess
import shutil
import urllib.parse
import uuid
ROOT=Path(__file__).resolve().parents[1]
env=os.environ.copy()
# This gate starts the executable it just built. Keep both Cargo invocations and
# metadata lookup in one cache outside the ordinary disposable workspace target.
env.setdefault('CARGO_TARGET_DIR',str(ROOT/'.local/acceptance-targets/queue-expiry'))
env.setdefault('CARGO_PROFILE_DEV_DEBUG','0')
env.setdefault('CARGO_INCREMENTAL','0')
for flag in ['ORANGE_REAL_WORKER_PROFILE','ORANGE_WEB_COMPUTE_TESTS','ORANGE_WORKER_HOST_TESTS','ORANGE_PRICED_WORKER_TESTS','ORANGE_WORKER_OUTPUT_TESTS','ORANGE_WORKER_RENEWAL_TESTS','ORANGE_CLEANUP_PROTOCOL_TESTS','ORANGE_CLEANUP_REAL_TESTS','ORANGE_CANCEL_PROTOCOL_TESTS','ORANGE_CANCEL_REAL_TESTS','ORANGE_JOB_QUERY_TESTS','ORANGE_WITHDRAW_TESTS','ORANGE_QUEUE_EXPIRY_TESTS','ORANGE_SUBMIT_CRASH_TEST','ORANGE_TEST_INSTALLED_VERSIONED_CPU','ORANGE_TEST_WORKER_VERSIONED_CONFIG','ORANGE_TEST_INSTALLED_WORKER_GATEWAY']:
    env.pop(flag,None)
env['ORANGE_QUEUE_EXPIRY_TESTS']='1'
# The maintenance daemon scans the real queue, not a test-owner filter. Give it
# an actual isolated database so unrelated historical fixtures cannot determine
# whether this test's Job happens to land in its first bounded batch.
source=urllib.parse.urlsplit(env.get('ORANGE_TEST_DATABASE_URL') or (ROOT/'.local/database-url').read_text().strip())
if source.scheme not in ('postgres','postgresql') or source.hostname not in ('127.0.0.1','localhost','::1'):
    raise SystemExit('Queue-expiration acceptance requires an explicit local PostgreSQL URL')
psql=shutil.which('psql') or '/opt/homebrew/opt/postgresql@17/bin/psql'
pg=env.copy()
pg.update(PGHOST=source.hostname,PGPORT=str(source.port or 5432),PGUSER=urllib.parse.unquote(source.username or ''),PGPASSWORD=urllib.parse.unquote(source.password or ''),PGDATABASE=urllib.parse.unquote(source.path.lstrip('/')))
pg['PGCONNECT_TIMEOUT']='5'
for key,value in urllib.parse.parse_qsl(source.query):
    if key=='sslmode':pg['PGSSLMODE']=value
name='orange_expiry_test_'+uuid.uuid4().hex
def query(sql):
    return subprocess.check_output([psql,'-X','-w','-v','ON_ERROR_STOP=1','-At','-c',sql],env=pg,text=True).strip()
query('CREATE DATABASE "'+name+'"')
print('Actual isolated maintenance test database: '+name,flush=True)
try:
    env['ORANGE_TEST_DATABASE_URL']=urllib.parse.urlunsplit(source._replace(path='/'+name))
    expected={
        'expired_unbound_job_releases_all_original_buckets_once_even_for_restricted_owner',
        'expiry_removes_only_its_bound_input_pin_and_preserves_other_references',
        'offered_expiry_cannot_issue_a_late_start_or_claim_resource_cleanup',
        'accepted_execution_never_uses_queue_refund_even_if_a_stale_state_is_injected',
        'expiry_ledger_failure_rolls_back_and_concurrent_user_cancel_refunds_once',
        'actual_user_api_expires_queued_work_without_an_artifact_writer',
        'bounded_scan_passes_persistent_failures_and_retries_them_after_wrap',
    }
    with subprocess.Popen([os.sys.executable,ROOT/'scripts/check-worker-session.py'],cwd=ROOT,env=env,
                          stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True) as child:
        for line in child.stdout:
            print(line,end='',flush=True)
            case=re.fullmatch(r'test input_cases::queue_expiry::(\w+) \.\.\. ok',line.rstrip())
            if case:expected.discard(case[1])
        if child.wait() or expected:
            raise RuntimeError("Queue expiry suite incomplete; missing cases: "+", ".join(sorted(expected)))

finally:
    # The owned test process has exited. Never force-disconnect other sessions.
    if query("SELECT count(*) FROM pg_stat_activity WHERE datname='"+name+"'")!='0':
        raise RuntimeError('Owned acceptance database still has connections; retained '+name)
    query('DROP DATABASE "'+name+'"')
print('PASS actual deadline/bucket/ledger/reference checks and owned API maintenance; start-granted work remains separate, no physical resource-release certification')
