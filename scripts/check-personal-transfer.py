#!/usr/bin/env python3.12
"""Exercise the personal writer fence entirely in a fresh loopback PG cluster."""
import argparse
import hashlib
import http.client
from urllib.parse import urlsplit
from contextlib import ExitStack
import json
import os
from pathlib import Path
import runpy
import secrets
import subprocess
import sys
import tempfile
import time

from local_test_model_memory import weight_slot
from platform_package_smoke import listening, request

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / 'distribution/personal'
SCRIPTS = ROOT / 'scripts'


def verify_access(endpoint, folder, s3=None):
    server=urlsplit(endpoint)
    assert server.scheme=='http' and server.hostname=='127.0.0.1'
    context=json.loads((folder/'private-read.json').read_bytes())
    def get(path, expected, bearer=False):
        assert path.startswith('/api/v1/')
        conn=http.client.HTTPConnection(server.hostname, server.port, timeout=6)
        try:
            headers=({'Authorization':'Bearer '+context['result']} if bearer else
                     {'Cookie':context['cookie'],'Origin':'https://127.0.0.1:8443'})
            conn.request('GET',path,headers=headers)
            response=conn.getresponse()
            data=response.read(131073)
            assert response.status==expected, (expected,response.status)
            assert len(data)<=131072
            if expected!=200:
                assert b'orange' not in data.lower() and b'isolated object' not in data
            return data
        finally:
            conn.close()

    approved=json.loads(get(context['live_path'],200,True))
    assert hashlib.sha256(approved['text'].encode()).hexdigest()==context['digest']
    get(context['old_path'],404,True)
    for label,job,status in [('active','live_job',200),('withdrawn','old_job',404)]:
        artifact=context[label]
        owner='/api/v1/owners/'+artifact['owner_id']
        base=owner+'/uploads/'+artifact['upload_id']
        get(owner+'/jobs/'+context[job]+'/result',status)
        get(base,status)
        get(base+'/retention',status)
        body=get(base+'/content?version_id='+artifact['version_id'],status)
        if status==200:
            assert hashlib.sha256(body).hexdigest()==artifact['sha256']
    retired=context['deleted']
    get('/api/v1/owners/'+retired['owner_id']+'/uploads/'+retired['upload_id']+
        '/content?version_id='+retired['version_id'],410)
    print('PERSONAL_RESTORED answer=200 bytes=verified withdrawn=404 metadata=404 retention=404 deleted=410',flush=True)
    if s3:
        s3.remove_fixture_pin()
        active=context['active']
        resource='/api/v1/owners/'+active['owner_id']+'/uploads/'+active['upload_id']
        get(context['live_path'],503,True)
        get(resource+'/content?version_id='+active['version_id'],503)
        get(context['old_path'],404,True)
        print('PERSONAL_S3_READ missing_pin=503 bytes=503 withdrawn=404 fallback=none',flush=True)


def check_service(cluster, folder, config, api, runtime, smoke, s3=None):
    tools = TOOLS
    if api.parent.name == 'bin':
        tools = api.parent.parent
        assert api.name == 'orange-user-api' and (tools/'manifest.json').is_file()
        subprocess.run([sys.executable,'-I',tools/'verify.py'],cwd=tools,check=True)
        assert json.loads((tools/'manifest.json').read_bytes())['native_source'] == subprocess.check_output(
            ['git','rev-parse','HEAD'],cwd=ROOT,text=True).strip()
    elif s3:
        assert api == (ROOT/'target/debug/orange-user-api').resolve(strict=True)
    def new(suffix):
        name = 'orange_trial_' + suffix
        cluster.sql('postgres', f'CREATE DATABASE {name}')
        cluster.sql('postgres', f'REVOKE CONNECT ON DATABASE {name} FROM PUBLIC')
        path = folder / suffix
        path.write_text(cluster.url + name)
        return name, path

    def settings(name):
        return dict(PATH=os.defpath, DATABASE_URL=cluster.url + name, ORANGE_ENV='development',
                    ORANGE_USER_BIND='127.0.0.1:0', ORANGE_USER_CONFIG_FILE=str(config))

    def pg(name):
        return dict(PATH=os.defpath, PGHOST='127.0.0.1', PGPORT=str(cluster.port),
                    PGDATABASE=name, PGUSER=cluster.user, PGPASSWORD=cluster.password)

    def ctl(path, *action, refuse=False):
        which = 'trial.py' if action and action[0] in ('start', 'pause', 'resume') else 'transfer.py'
        flag = '--database-url-file' if which == 'trial.py' else '--source-url-file'
        result = subprocess.run([sys.executable, '-I', tools / which, flag, path, *action],
                                capture_output=True, text=True, timeout=75)
        if refuse:
            assert result.returncode != 0
            return
        assert result.returncode == 0, result.stderr[-220:]
        return json.loads(result.stdout)

    src, origin = new('origin')
    dst, target = new('destination')
    stale, clone = new('older')
    objects=folder/'objects'
    roots=[] if smoke or s3 else [objects]
    versioned=[s3.reader] if s3 else []
    move = ['--transfer', '--target-url-file', target]
    if s3:
        move+=['--s3-config',s3.reader]
    elif not smoke:
        move+=['--object-root', objects]
    dump = folder / 'prior.dump'

    def snapshot():
        subprocess.run([cluster.tools / 'pg_dump', '-Fc', '-w', '-f', dump],
                       env=pg(src), check=True, timeout=15)

    subprocess.run([api, '--migrate-development'], env=settings(src), check=True, timeout=40)
    if smoke:
        ctl(origin, 'start')
        snapshot()
    else:
        lock = json.loads((ROOT / 'config/local-model.lock.json').read_text())['model']
        assert lock['repository'] == 'Qwen/Qwen2.5-0.5B-Instruct-GGUF'
        env = {k:v for k,v in os.environ.items() if not k.startswith(('PG', 'ORANGE_', 'STRIPE_'))}
        env.update(CARGO_NET_OFFLINE='true', ORANGE_PERSONAL_ORDER_TEST='first',
                   ORANGE_TEST_USER_CONFIG_FILE=str(config), ORANGE_TEST_DATABASE_URL=cluster.url+src,
                   ORANGE_TRIAL_DATABASE_FILE=str(origin), ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime),
                   ORANGE_TEST_PYTHON=sys.executable, ORANGE_TEST_PERSONAL_SNAPSHOT=str(folder))
        if s3:
            env['ORANGE_TEST_WORKER_VERSIONED_CONFIG']=str(s3.writer)
        with weight_slot(runtime / (lock['sha256'] + '.gguf'), lock), subprocess.Popen(
                [sys.executable, '-B', SCRIPTS / 'check-real-worker.py'], cwd=ROOT, env=env) as runner:
            until = time.monotonic()+600
            while not (folder / 'held').exists():
                assert runner.poll() is None and time.monotonic()<until, 'Queued phase not reached'
                time.sleep(.1)
            try:
                assert ctl(origin)['blocker']=='pending_job'
                ctl(origin, *move, refuse=True)
                snapshot()
            finally:
                (folder / 'copied').touch()
            assert runner.wait(timeout=180)==0
    subprocess.run([cluster.tools / 'pg_restore','--single-transaction','--exit-on-error',
                    '-d', stale, dump], env=pg(stale), check=True, timeout=50)
    assert not ctl(clone)['current']
    ctl(clone, 'resume', refuse=True)
    def denied(name):
        for mode in ('apply','verify'):
            result = subprocess.run([api], env=dict(settings(name),ORANGE_SERVICE_SCHEMA_MODE=mode),
                                    capture_output=True, timeout=15)
            assert result.returncode and b'listening on' not in result.stderr
            assert json.loads(result.stderr)['code']=='PERSONAL_WRITER_FENCED'
        issue = subprocess.run([api.with_name('orange-worker-gateway'), 'issue-one', folder/'absent'],
                               env=settings(name), capture_output=True, timeout=15)
        assert issue.returncode and json.loads(issue.stderr)['code']=='PERSONAL_WRITER_FENCED'
    denied(stale)
    if not smoke:
        def held_copy():
            return cluster.sql(stale, """SELECT count(*),coalesce(sum(j.reserved),0),
                   (SELECT count(*) FROM worker_execution_attempts a JOIN personal_trial_holds h USING(job_id))
                   FROM jobs j JOIN personal_trial_holds h USING(job_id)
                   JOIN personal_invites i ON i.invite_id=h.invite_id
                   WHERE j.execution_state='queued' AND h.charge IS NULL AND i.revoked_at IS NULL""")
        count, held, attempts = map(int,held_copy().split('|'))
        assert count==1 and held>0 and attempts==0
        assert ctl(clone)['blocker']=='pending_job'
        print(f'PERSONAL_STALE held={held} attempts=0 old_access=denied recovered_readers=0',flush=True)
    # The current database must not be moved into a previously restored target.
    ctl(origin, 'pause')
    until = time.monotonic()+52
    while ctl(origin)['blocker']=='worker_lease' and time.monotonic()<until:
        time.sleep(1)
    assert ctl(origin)['blocker'] is None, ctl(origin)
    if not smoke:
        ctl(origin,'--transfer','--target-url-file',target,refuse=True)
        data=json.loads((folder/'private-read.json').read_bytes())
        def published(db, artifact):
            import uuid
            uid=uuid.UUID(artifact['artifact_id'])
            key=cluster.sql(db,f"SELECT published_key FROM artifact_transfers WHERE artifact_id='{uid}' AND state='attached'")
            assert key.startswith('published-') and str(uuid.UUID(key[10:]))==key[10:]
            return objects/key
        active=published(src,data['active'])
        if s3:
            audit=subprocess.run([api,'--audit-personal-s3'],env=dict(settings(src),
                ORANGE_ARTIFACT_S3_CONFIG=str(s3.reader)),capture_output=True,timeout=30)
            assert audit.returncode==0, "Read-only source audit failed"
            assert json.loads(audit.stdout)['verified']>0
            ctl(origin,*move[:-1],s3.other,refuse=True)
            assert ctl(origin)['current']
            assert cluster.sql(dst,"SELECT to_regclass('public.personal_transfer_in_progress') IS NULL")=='t'
            s3.supersede(active.name,data['active']['sha256'])
            print('PERSONAL_S3_AUDIT missing_root=denied wrong_prefix=denied newer_version=present',flush=True)
        else:
            original=active.read_bytes()
            assert original and hashlib.sha256(original).hexdigest()==data['active']['sha256']
            try:
                active.write_bytes(bytes([original[0]^1])+original[1:])
                ctl(origin,*move,refuse=True)
                assert ctl(origin)['current']
                assert cluster.sql(dst,"SELECT to_regclass('public.personal_transfer_in_progress') IS NULL")=='t'
            finally:
                active.write_bytes(original)
            print('PERSONAL_OBJECT_AUDIT missing_root=denied tamper=denied target_untouched=true',flush=True)
    ctl(origin, '--transfer', '--target-url-file', clone, refuse=True)
    assert ctl(origin)['current']
    with listening(api, settings(src), 'User API') as endpoint:
        assert request(endpoint,'/api/v1/session')[0]==401
        ctl(origin, *move, refuse=True)
        assert ctl(origin)['current']
        assert cluster.sql(dst,"SELECT to_regclass('public.personal_transfer_in_progress') IS NULL")=='t'
    source_facts = """SELECT count(*),coalesce(sum(r.charge),0),
        (SELECT count(*) FROM ledger_transactions),
        (SELECT count(*) FROM worker_execution_attempts a JOIN personal_trial_holds h USING(job_id)),
        (SELECT count(*) FROM personal_trial_holds h JOIN personal_invites i USING(invite_id)
           WHERE i.revoked_at IS NOT NULL),
        (SELECT count(*) FROM wallets WHERE reserved_gift+reserved_earned+reserved_purchased>0)
        FROM personal_trial_receipts r WHERE r.verified"""
    before = cluster.sql(src, source_facts)
    if not smoke:
        verified, charge, ledger, attempts, revoked, reserved = map(int,before.split('|'))
        assert verified==2 and charge>0 and ledger>0 and attempts==2 and revoked==1 and reserved==0
    # Inject a controller interruption AFTER PostgreSQL commits closing
    # the old database. The retry uses a new process and the same real data.
    import importlib.util
    spec=importlib.util.spec_from_file_location('isolated_transfer',tools/'transfer.py')
    transfer=importlib.util.module_from_spec(spec)
    spec.loader.exec_module(transfer)
    execute=transfer.query
    def interrupt(env,sql,**kw):
        result=execute(env,sql,**kw)
        if 'ALTER DATABASE' in sql:
            raise InterruptedError('stop after source closure')
        return result
    transfer.query=interrupt
    try:
        transfer.move(transfer.connection(origin), transfer.connection(target),roots,versioned)
    except InterruptedError as exc:
        assert str(exc)=='stop after source closure'
    else:
        raise AssertionError('Source closure was not reached')
    assert cluster.sql('postgres',f"SELECT datallowconn FROM pg_database WHERE datname='{src}'")=='f'
    denied(dst)
    if s3:
        changed=s3.replace_marker()
        try:
            ctl(origin,*move,refuse=True)
            assert not ctl(target)['current']
        finally:
            s3.restore_marker(changed)
        print('PERSONAL_S3_RESUME replaced_root_version=denied marker_restored=true',flush=True)
    elif not smoke:
        saved_object=folder/'parked'
        active.rename(saved_object)
        try:
            active.symlink_to(saved_object)
            ctl(origin,*move,refuse=True)
            assert not ctl(target)['current']
        finally:
            if active.is_symlink():
                active.unlink()
            saved_object.rename(active)
        print('PERSONAL_OBJECT_RESUME linked_file=denied',flush=True)
    assert ctl(target)['sealed'] and not ctl(target)['current']
    # A bad local checkpoint must not be treated as a successful cutover.
    # Restore this deliberately corrupted test value only, never data rows.
    saved = cluster.sql(dst, 'SELECT facts FROM personal_transfer_in_progress')
    assert len(saved)==64 and all(c in '0123456789abcdef' for c in saved)
    cluster.sql(dst, "UPDATE personal_transfer_in_progress SET facts=repeat('0',64)")
    ctl(origin,*move,refuse=True)
    assert not ctl(target)['current']
    cluster.sql(dst, f"UPDATE personal_transfer_in_progress SET facts='{saved}'")
    print('PERSONAL_TRANSFER_GAP old_connections=off new_listener=denied bad_checkpoint=denied',flush=True)
    assert ctl(origin, *move)['state']=='transferred_paused'

    assert ctl(origin, *move)['state']=='already_transferred'
    assert cluster.sql('postgres',f"SELECT datallowconn FROM pg_database WHERE datname='{src}'")=='f'
    assert ctl(target)==dict(current=True,paused=True,sealed=False,blocker=None)
    assert cluster.sql(dst,source_facts)==before
    environment=settings(dst)
    if not smoke:
        wrong=folder/'unbound'
        wrong.mkdir(mode=0o700)
        environment.update(ORANGE_ARTIFACT_BYTE_LIMIT='1048576',ORANGE_ARTIFACT_RECORD_LIMIT='100')
        refused=subprocess.run([api],env=dict(environment,ORANGE_ARTIFACT_ROOT=str(wrong)),
                               timeout=10,capture_output=True)
        assert refused.returncode and b'listening on' not in refused.stderr
        assert not list(wrong.iterdir())
        assert cluster.sql(dst,'SELECT count(*) FROM artifact_capacity')=='1'
        if s3:
            refused=subprocess.run([api],env=dict(environment,ORANGE_ARTIFACT_S3_CONFIG=str(s3.other)),
                                   timeout=10,capture_output=True)
            assert refused.returncode and b'listening on' not in refused.stderr
            assert s3.provider('GET','different/.orange-artifact-root')[0]==404
            environment['ORANGE_ARTIFACT_S3_CONFIG']=str(s3.writer)
        else:
            environment['ORANGE_ARTIFACT_ROOT']=str(objects)
    with listening(api, environment, 'User API') as endpoint:
        assert request(endpoint,'/api/v1/session')[0]==401
        if not smoke:
            verify_access(endpoint,folder,s3)
    assert cluster.sql(dst,source_facts)==before
    denied(stale)
    if s3:
        invalid=subprocess.run([api,'--audit-personal-s3'],
             env=dict(settings(dst),ORANGE_ARTIFACT_S3_CONFIG=str(s3.reader)),capture_output=True,timeout=30)
        assert invalid.returncode and not invalid.stdout
        assert cluster.sql(dst,source_facts)==before
        print('PERSONAL_S3_MISSING pinned_version=absent newer_version=available audit=denied',flush=True)
    if not smoke:
        assert held_copy()==f'1|{held}|0'
        print(f'PERSONAL_WRITER settled=2 charge={charge} ledger={ledger} attempts=2 withdrawn=1 reserved=0')
    print('PASS stale copy denied, live source refused, old database fenced, transfer retry idempotent, target paused')


def main():
    if not __debug__:
        raise SystemExit('Assertions required')
    cli = argparse.ArgumentParser()
    cli.add_argument('--pg-bin',type=Path,default=Path('/opt/homebrew/opt/postgresql@17/bin'))
    cli.add_argument('--runtime',type=Path,default=ROOT/'.local/model-runtime')
    cli.add_argument('--binary',type=Path,default=ROOT/'target/debug/orange-user-api')
    cli.add_argument('--smoke',action='store_true',help='Empty trial only, no model')
    args=cli.parse_args()
    exercise(args)


def exercise(args,s3=None):
    assert __debug__
    os.umask(0o077)
    cluster_class=runpy.run_path(str(SCRIPTS/'check-index-clusters.py'))['Cluster']
    discovery=runpy.run_path(str(SCRIPTS/'check-personal-http-metrics.py'))['discovery']
    with tempfile.TemporaryDirectory(prefix='oa-transfer-test-',dir='/private/tmp') as tmp, ExitStack() as stack:
        folder=Path(tmp)
        cluster=cluster_class(args.pg_bin,folder/'pg','transfer')
        cluster.start()
        stack.callback(cluster.stop)
        config=folder/'user.json'
        config.write_text(json.dumps(dict(issuer=stack.enter_context(discovery()), environment='dev',
            client_id='orange-user',client_secret=secrets.token_hex(32), required_acr='1',
            user_origin='https://127.0.0.1:8443')))
        check_service(cluster,folder,config,args.binary.resolve(strict=True),args.runtime.resolve(),args.smoke,s3)


if __name__=='__main__':
    main()
