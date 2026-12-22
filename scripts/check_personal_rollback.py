#!/usr/bin/env python3.12
"""A personal checkout and a non-empty rollback on disposable local databases only."""
from contextlib import ExitStack
from pathlib import Path
import argparse
import hashlib
import json
import os
import re
import runpy
import secrets
import subprocess
import sys
import tarfile
import tempfile
import time

TOP = Path(__file__).resolve().parents[1]
SERVER = TOP / 'server'
DESKTOP = TOP / 'apps/desktop'
SCRIPTS = SERVER / 'scripts'
sys.path.insert(0, str(SCRIPTS))
from local_test_model_memory import weight_slot
from owned_postgres import database
from platform_package_smoke import listening, request

# Compare complete records, including effective authority, rather than only totals.
TABLES = ('ledger_transactions', 'ledger_entries', 'wallets', 'test_purchase_lots',
          'test_job_lot_allocations', 'personal_test_checkouts', 'jobs', 'personal_text_reviews',
          'personal_text_approvals', 'personal_trial_holds', 'personal_invites',
          'personal_listings', 'personal_job_grants', 'personal_regions', 'personal_public_heads',
          'personal_public_events', 'worker_execution_attempts', 'job_response_commits')


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def unpack(archive, digest, dest):
    require(not archive.is_symlink() and archive.is_file(), 'Expected a regular service archive')
    with archive.open('rb') as stream:
        require(hashlib.file_digest(stream, 'sha256').hexdigest() == digest, 'Service digest mismatch')
    with tarfile.open(archive) as bundle:
        bundle.extractall(dest, filter='data')
    root = dest / 'orange-platform'
    subprocess.run([sys.executable, '-I', root / 'verify.py'], cwd=root, check=True)
    for program in (root / 'bin').iterdir():
        subprocess.run(['codesign', '--verify', '--strict', program], check=True)
    return root


def migrate(service, url):
    env = dict(PATH=os.defpath, DATABASE_URL=url, ORANGE_ENV='development')
    subprocess.run([service / 'bin/orange-user-api', '--migrate-development'],
                   cwd=service, env=env, check=True, timeout=90)


def start_private_api(service, url, config):
    env = dict(PATH=os.defpath, DATABASE_URL=url, ORANGE_ENV='development',
               ORANGE_USER_CONFIG_FILE=str(config), ORANGE_USER_BIND='127.0.0.1:0')
    with listening(service / 'bin/orange-user-api', env, 'User API') as origin:
        require(request(origin, '/api/v1/session')[0] == 401, 'Unauthenticated access after restore')


def deny_restored_trial(service, url, config):
    env = dict(PATH=os.defpath, DATABASE_URL=url, ORANGE_ENV='development',
               ORANGE_USER_CONFIG_FILE=str(config), ORANGE_USER_BIND='127.0.0.1:0')
    for binary, options in [('orange-user-api', []), ('orange-worker-gateway', ['issue-one', 'not-a-credential'])]:
        for mode in ('apply', 'verify'):
            result = subprocess.run([service / 'bin' / binary, *options], capture_output=True,
                                    cwd=service, env=dict(env, ORANGE_SERVICE_SCHEMA_MODE=mode), timeout=15)
            require(result.returncode and b'listening on' not in result.stderr
                    and json.loads(result.stderr)['code'] == 'PERSONAL_WRITER_FENCED',
                    'Unverified prior trial did not hit the writer fence')


def check_legacy_start(cluster, previous, candidate, folder, config):
    """Only use databases created inside the temporary private cluster."""
    name = 'orange_trial_preflight'
    cluster.sql('postgres', f'CREATE DATABASE {name}')
    url = cluster.url + name
    migrate(previous, url)
    path = folder / 'preflight-url'
    path.write_text(url)
    command = [sys.executable, '-I', previous / 'trial.py', '--database-url-file', path]
    subprocess.run([*command, 'start'], cwd=previous, check=True, stdout=subprocess.DEVNULL)
    def history():
        return cluster.sql(name, """
            SELECT max(version), count(*), (SELECT epoch FROM personal_trial),
                   to_regclass('public.personal_trial_writer') IS NOT NULL
            FROM _sqlx_migrations WHERE success""")
    before = history()
    require(before.endswith('|1|f'), 'Fresh unfenced trial expected')
    try:
        deny_restored_trial(candidate, url, config)
    finally:
        after = history()
        print(f'PERSONAL_PREFLIGHT initial={before} after={after}', flush=True)
        require(before == after, 'Listener mutated an old trial before refusing it')
    # The database fence has to run before starting a model. Supplying an
    # absent private meter file here makes accidental access fail the test.
    env = dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV='development',
               ORANGE_USER_CONFIG_FILE=str(config),ORANGE_USER_BIND='127.0.0.1:0',
               ORANGE_METER_CONFIG=str(folder/'absent-meter.json'))
    refused = subprocess.run([candidate/'bin/orange-user-api'], env=env, capture_output=True, timeout=15)
    require(refused.returncode and json.loads(refused.stderr)['code']=='PERSONAL_WRITER_FENCED',
            'The old trial was not rejected before loading the meter')
    start_private_api(previous, url, config)
    require(before == history(), 'The original application cannot resume safely')
    print('PERSONAL_PREFLIGHT_OK old_app_reopened=true meter_skipped=true')


def first_purchase(root, url, config, runtime, app):
    subprocess.run(['codesign', '--verify', '--strict', '--deep', app], check=True)
    bridge = app / 'Contents/Frameworks/orange_desktop_bridge.framework/orange_desktop_bridge'
    pin = json.loads((SERVER / 'config/local-model.lock.json').read_bytes())['model']
    require(pin['repository'] == 'Qwen/Qwen2.5-0.5B-Instruct-GGUF', 'Expected the 0.5B test pin')
    dsn = root / 'fixture-url'
    dsn.write_text(url)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('ORANGE_', 'STRIPE_', 'PG'))}
    env.update(CARGO_NET_OFFLINE='true', ORANGE_TEST_DATABASE_URL=url,
               ORANGE_TEST_USER_CONFIG_FILE=str(config), ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime),
               ORANGE_TRIAL_DATABASE_FILE=str(dsn), ORANGE_TEST_PYTHON=sys.executable,
               ORANGE_PERSONAL_ORDER_TEST='first', ORANGE_FIRST_DESKTOP=str(DESKTOP),
               ORANGE_FIRST_BRIDGE=str(bridge.resolve(strict=True)))
    env['ORANGE_TEST_PERSONAL_OBJECTS'] = str(root)
    with weight_slot(runtime / (pin['sha256'] + '.gguf'), pin):
        run = subprocess.run([sys.executable, '-B', SCRIPTS / 'check-real-worker.py'],
                             env=env, cwd=SERVER, timeout=1200, check=True, stdout=subprocess.PIPE, text=True)
    lines = [s for s in run.stdout.splitlines() if s.startswith(('PERSONAL_FIRST ', 'PERSONAL_DESKTOP '))]
    require(len(lines) == 2 and any('withdrawn_read=denied' in s for s in lines)
            and any('original_read=true' in s for s in lines), 'Missing first-order and withdrawal evidence')
    for line in lines:
        print(line, flush=True)


def inspect(cluster, name):
    # Do not export IDs, grants, inputs or results. PostgreSQL computes the
    # equality checks internally and only digests leave these local databases.
    fingerprints = {}
    for table in TABLES:
        fingerprints[table] = cluster.sql(name, f"""
            SELECT encode(sha256(convert_to(coalesce(jsonb_agg(to_jsonb(t) ORDER BY to_jsonb(t)::text)::text,'[]'),
                                           'UTF8')), 'hex') FROM public.{table} t""")
    facts = json.loads(cluster.sql(name, """
        SELECT json_build_object(
          'ledger_transactions',(SELECT count(*) FROM ledger_transactions),
          'ledger_entries',(SELECT count(*) FROM ledger_entries),
          'imbalances',(SELECT count(*) FROM (
              SELECT t.transaction_id FROM ledger_transactions t LEFT JOIN ledger_entries e USING(transaction_id)
              GROUP BY t.transaction_id HAVING sum(e.amount::numeric) IS DISTINCT FROM 0::numeric OR count(e.account)<2
          ) bad),
          'verified_orders',(SELECT count(*) FROM personal_trial_receipts WHERE verified),
          'withdrawn_sources',(SELECT count(*) FROM jobs j JOIN personal_text_reviews r USING(quote_id)
              JOIN personal_invites i ON i.invite_id=r.friend_id WHERE i.revoked_at IS NOT NULL),
          'closed_grants',(SELECT count(*) FROM personal_job_grants WHERE revoked),
          'jp_paused',(SELECT NOT accepting AND epoch=2 FROM personal_regions WHERE region_id='jp'),
          'settled',(SELECT count(*) FROM personal_trial_receipts r JOIN wallets w ON w.owner_id=r.buyer
              JOIN wallets v ON v.owner_id=r.provider JOIN test_job_lot_allocations a USING(job_id)
              JOIN test_purchase_lots l ON l.order_id=a.order_id AND l.owner_id=r.buyer
              WHERE r.verified AND r.charge>0 AND r.charge=r.provider_pending+r.platform_fee
                AND r.provider_pending=v.pending_earned AND r.charge=a.charged AND l.available=w.purchased
                AND l.spent=r.charge AND l.available+l.spent=9000 AND w.reserved_purchased=0 AND l.job_held=0)
        )"""))
    require(facts['ledger_transactions'] > 0 and facts['imbalances'] == 0 and facts['jp_paused']
            and facts['closed_grants'] >= 5 and facts['verified_orders'] == facts['settled'] == 1
            and facts['withdrawn_sources'] == 1, f'Unexpected aggregate facts {facts}')
    return fingerprints, facts


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--previous', required=True, type=Path, help='Previous verified release directory')
    cli.add_argument('--unfenced', type=Path, help='A trusted pre-150 trial package directory for the startup regression')
    cli.add_argument('--candidate', required=True, type=Path, help='Candidate personal service archive')
    cli.add_argument('--sha256', required=True)
    cli.add_argument('--app', required=True, type=Path)
    cli.add_argument('--runtime', type=Path, default=Path(os.environ.get('ORANGE_MODEL_RUNTIME',SERVER / '.local/model-runtime')))
    cli.add_argument('--pg-bin', type=Path, default=Path('/opt/homebrew/opt/postgresql@17/bin'))
    args = cli.parse_args()
    os.umask(0o077)
    previous = json.loads((args.previous / 'verification.json').read_bytes())['service']
    require(re.fullmatch(r'orange-personal-macos-arm64-[0-9a-f]+\.tar\.gz', previous['archive']),
            'Unexpected prior service name')
    cluster_type = runpy.run_path(str(SCRIPTS / 'check-index-clusters.py'))['Cluster']
    discover = runpy.run_path(str(SCRIPTS / 'check-personal-http-metrics.py'))['discovery']
    with tempfile.TemporaryDirectory(prefix='oa-rb-', dir='/private/tmp') as tmp, ExitStack() as stack:
        root = Path(tmp)
        prior = unpack(args.previous / previous['archive'], previous['sha256'], root / 'prior')
        current = unpack(args.candidate, args.sha256, root / 'current')
        manifest = json.loads((current / 'manifest.json').read_bytes())
        require(manifest['native_source'] == subprocess.check_output(
            ['git', 'rev-parse', 'HEAD'], text=True, cwd=SERVER).strip(), 'Wrong candidate source')
        cluster = cluster_type(args.pg_bin, root / 'db', 'rollback')
        cluster.start()
        stack.callback(cluster.stop)
        issuer = stack.enter_context(discover())
        config = root / 'user.json'
        config.write_text(json.dumps(dict(issuer=issuer, environment='dev', client_id='orange-user',
            client_secret=secrets.token_hex(32), required_acr='1', user_origin='https://127.0.0.1:8443')))
        def fresh():
            return stack.enter_context(database(cluster.folder / 'database-url', 'orange_trial_'))
        def client(db):
            return dict(PATH=os.defpath, PGUSER=cluster.user, PGPASSWORD=cluster.password,
                        PGHOST='127.0.0.1', PGPORT=str(cluster.port), PGDATABASE=db, PGCONNECT_TIMEOUT='5')
        if args.unfenced is not None:
            ref = json.loads((args.unfenced / 'verification.json').read_bytes())['service']
            require(138 <= ref['schema_version'] < 150 and
                    re.fullmatch(r'orange-personal-macos-arm64-[0-9a-f]{16}\.tar\.gz', ref['archive']),
                    'Expected a pre-fence personal trial archive')
            historical = unpack(args.unfenced / ref['archive'], ref['sha256'], root / 'unfenced')
            check_legacy_start(cluster, historical, current, root, config)
        empty, target = fresh()
        for _ in range(2):
            migrate(current, target)
        row = cluster.sql(empty, 'SELECT count(*),max(version),(SELECT count(*) FROM ledger_transactions) '
                                 'FROM _sqlx_migrations WHERE success')
        size = len([item for item in manifest['sha256'] if item.startswith('migrations/')])
        require(row == f"{size}|{manifest['schema_version']}|0", 'Empty-database migration mismatch')
        print(f"PERSONAL_SERVICE executables=6 verified=true migrations={size} schema={manifest['schema_version']} repeat=true ledger_entries=0")
        name, url = fresh()
        protected = manifest['schema_version'] >= 150
        if protected:
            # Never give an old binary access to a newer ledger or an unverified backup.
            old_name, old_url = fresh()
            migrate(prior, old_url)
            source = root / 'legacy-url'
            source.write_text(old_url)
            old_ctl = [sys.executable, '-I', prior / 'trial.py', '--database-url-file', source]
            for action in ['start', 'pause']:
                subprocess.run([*old_ctl, action], cwd=prior, stdout=subprocess.DEVNULL, check=True)
            start_private_api(prior, old_url, config)
            prior_status = cluster.sql(old_name, 'SELECT paused,epoch FROM personal_trial')
            require(prior_status == 't|2', 'Unexpected prior admission epoch')
            dump = root / 'paused.dump'
            subprocess.run([args.pg_bin / 'pg_dump', '-Fc', '-f', dump], env=client(old_name), check=True)
            copy_name, copy_url = fresh()
            subprocess.run([args.pg_bin / 'pg_restore', '--exit-on-error', '--single-transaction',
                            '-d', copy_name, dump], env=client(copy_name), check=True)
            migrate(current, copy_url)
            deny_restored_trial(current, copy_url, config)
            require(cluster.sql(copy_name, 'SELECT paused,epoch FROM personal_trial') == prior_status
                    and cluster.sql(old_name, 'SELECT paused,epoch FROM personal_trial') == prior_status,
                    'A failed adoption changed the paused trial')
            start_private_api(prior, old_url, config)
            print(f"PERSONAL_PRIOR schema={previous['schema_version']} original=paused copy=denied "
                  "user_api=blocked issuer=blocked modes=apply,verify original_reopened=true", flush=True)
        live = current if protected else prior
        migrate(live, url)
        first_purchase(root, url, config, args.runtime.resolve(strict=True), args.app.resolve(strict=True))
        ctl = [sys.executable, '-I', live / 'trial.py', '--database-url-file', root / 'fixture-url']
        subprocess.run([*ctl, 'region', 'jp', 'pause', '--epoch', '1'], cwd=live,
                       stdout=subprocess.DEVNULL, check=True)
        if protected:
            subprocess.run([*ctl, 'pause'], cwd=current, stdout=subprocess.DEVNULL, check=True)
            deadline = time.monotonic() + 50
            while cluster.sql(name, 'SELECT personal_move_blocker()') == 'worker_lease' and time.monotonic() < deadline:
                time.sleep(1)
            require(not cluster.sql(name, 'SELECT personal_move_blocker()'), 'Source not quiescent')
        before = inspect(cluster, name)
        if protected:
            destination, new_url = fresh()
            cluster.sql('postgres', f'REVOKE CONNECT ON DATABASE "{destination}" FROM PUBLIC')
            target_file = root / 'transfer-target'
            target_file.write_text(new_url)
            transfer = [sys.executable, '-I', current / 'transfer.py', '--transfer', '--source-url-file',
                        root / 'fixture-url', '--target-url-file', target_file, '--object-root', root / 'objects']
            for expected in ['transferred_paused', 'already_transferred']:
                receipt = json.loads(subprocess.check_output(transfer, cwd=current))
                require(receipt.get('state') == expected, 'Unexpected transfer result')
            require(cluster.sql('postgres', f"SELECT datallowconn FROM pg_database WHERE datname='{name}'") == 'f',
                    'Old writer still reachable')
            start_private_api(current, new_url, config)
            require(inspect(cluster, destination) == before, 'Offline handoff altered personal facts')
            print('PERSONAL_ROLLBACK separate_db=true scope=current_schema_transfer prior_paused_copy=denied tables='
                  + str(len(TABLES)) + ' ' + json.dumps(before[1], sort_keys=True), flush=True)
            return
        dump = root / 'prior.dump'
        subprocess.run([args.pg_bin / 'pg_dump', '-Fc', '-f', dump], env=client(name), check=True)
        migrate(current, url)
        start_private_api(current, url, config)
        require(inspect(cluster, name) == before, 'Candidate changed pre-existing order facts')
        restored, old_url = fresh()
        subprocess.run([args.pg_bin / 'pg_restore', '--exit-on-error', '-d', restored, dump],
                       env=client(restored), check=True)
        migrate(prior, old_url)
        start_private_api(prior, old_url, config)
        require(inspect(cluster, restored) == before, 'Restored order facts differ')
        require(inspect(cluster, name) == before, 'Restore affected candidate database')
        print('PERSONAL_ROLLBACK separate_db=true both_api_401=true tables=' + str(len(TABLES)) + ' ' +
              json.dumps(before[1], sort_keys=True), flush=True)


if __name__ == '__main__':
    main()
