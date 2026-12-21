#!/usr/bin/env python3.12
"""Offline personal trial handoff between two operator-owned loopback databases.

No arbitrary backup can be promoted. Start only from the current, quiescent
writer. A failure after sealing can be resumed only with the same target.
"""
import argparse
import json
import os
import re
from pathlib import Path
import runpy
import shutil
import subprocess
import tempfile
import uuid

connection = runpy.run_path(str(Path(__file__).with_name('trial.py')))['connection']
LOCK = """BEGIN;
SET LOCAL search_path=pg_catalog,public;
DO $$ BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('personal-trial-operator',84));
END $$;
"""
OFFLINE = """
DO $$ BEGIN
    IF EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database()
              AND pid<>pg_backend_pid() AND backend_type='client backend')
       OR EXISTS(SELECT FROM pg_prepared_xacts WHERE database=current_database())
       OR NOT EXISTS(SELECT FROM pg_database WHERE datname=current_database()
                     AND pg_get_userbyid(datdba)=current_user) THEN
        RAISE EXCEPTION 'offline database owner required';
    END IF;
END $$;
"""
QUIET = OFFLINE + """
DO $$ BEGIN
    IF public.personal_move_blocker() IS NOT NULL OR
       NOT EXISTS (SELECT FROM public.personal_trial WHERE paused) THEN
        RAISE EXCEPTION 'stop intake and reconcile first';
    END IF;
END $$;
"""


# Bounded rolling digest. The controller only sees one digest; no individual
# session, grant, order or artifact content leaves the database in this query.
FACTS = """
SET LOCAL TIME ZONE 'UTC';
SET LOCAL bytea_output='hex';
SET LOCAL DateStyle='ISO, YMD';
CREATE FUNCTION pg_temp.personal_state() RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    rel text;
    item bytea;
    digest bytea := sha256(convert_to('orange-personal-sealed-v1','UTF8'));
BEGIN
    FOR rel IN SELECT c.relname::text FROM pg_class c JOIN pg_namespace n ON c.relnamespace=n.oid
        WHERE n.nspname='public' AND c.relkind='r'
          AND (c.relname ~ '^(personal_|worker_|test_|provider_earning|job_|artifact_)'
               OR c.relname IN ('users','owners','user_sessions','nodes','wallets','jobs','quotes',
                    'artifacts','ledger_transactions','ledger_entries','budget_roots','idempotency'))
          AND c.relname<>'personal_transfer_in_progress'
        ORDER BY c.relname::text COLLATE "C"
    LOOP
        digest:=sha256(digest || convert_to(rel,'UTF8'));
        FOR item IN EXECUTE format(
             'SELECT sha256(convert_to(to_jsonb(t)::text,''UTF8'')) FROM public.%I t ORDER BY 1',rel)
        LOOP
            digest:=sha256(digest || item);
        END LOOP;
    END LOOP;
    RETURN encode(digest,'hex');
END $$;
"""


def check(condition, message):
    if not condition:
        raise ValueError(message)


def run(env, name, *args, sql=None, timeout=30):
    program = shutil.which(name) or '/opt/homebrew/opt/postgresql@17/bin/' + name
    result = subprocess.run([program, *args], input=sql, env=env, capture_output=True,
                            text=True, timeout=timeout)
    # A PostgreSQL error may contain connection or row data.
    if result.returncode:
        code = re.search(r'(?m)^ERROR:\s+([0-9A-Z]{5})\s*$', result.stderr)
        state = code[1] if code else 'unavailable'
        stage = 'preflight'
        for key, label in [('CREATE TABLE public.personal_transfer_in_progress','reserve'),
                           ('SET successor_name','seal'),('ALTER DATABASE','close'),
                           ('WITH switched','activate')]:
            if key in (sql or ''):
                stage = label
        raise ValueError(f'{name} refused offline {stage} ({state}). No automatic failover.')
    return result.stdout.strip()


def query(env, sql, **values):
    flags = [flag for key, value in values.items() for flag in ('-v', f'{key}={value}')]
    return run(env, 'psql', '-XqAtw', '-v', 'ON_ERROR_STOP=1', '-v', 'VERBOSITY=sqlstate', *flags, sql=LOCK + sql + ';\nCOMMIT;')


def info(env, source):
    return json.loads(query(env, """
        SELECT json_build_object('source',s.oid,'enabled',s.datallowconn,'target',t.oid,
          'cluster',(SELECT system_identifier FROM pg_control_system()),
          'private',NOT EXISTS(SELECT FROM aclexplode(coalesce(t.datacl,acldefault('d',t.datdba))) g
             WHERE g.grantee<>t.datdba AND g.privilege_type='CONNECT'),
          'reserved',to_regclass('public.personal_transfer_in_progress') IS NOT NULL,
          'installed',to_regclass('public.personal_trial_writer') IS NOT NULL)
        FROM pg_database s, pg_database t
        WHERE s.datname=:'source' AND t.datname=current_database()
          AND s.datdba=t.datdba AND pg_get_userbyid(t.datdba)=current_user
          AND s.oid<>t.oid""", source=source))


def status(env):
    return json.loads(query(env, """
        SELECT json_build_object('current',public.personal_writer_current(),
            'paused',(SELECT paused FROM public.personal_trial),
            'sealed',EXISTS(SELECT FROM public.personal_trial_writer WHERE seal IS NOT NULL),
            'blocker',public.personal_move_blocker())"""))


def move(source, target, objects=(), versioned=()):
    for key in ('PGHOST', 'PGPORT', 'PGUSER'):
        check(source[key] == target[key], 'Use the same local cluster and database owner')
    origin, destination = source['PGDATABASE'], target['PGDATABASE']
    check(origin != destination, 'A distinct private target is required')
    state = info(target, origin)
    check(state['private'], 'Target must have no other CONNECT privileges')
    ids = dict(old=state['source'], new=state['target'], source=origin, target=destination)
    if state['installed'] and not state['reserved']:
        # A lost final reply must not perform a second activation.
        done = query(target, """
            SELECT public.personal_writer_current() AND previous_db=:old AND previous_name=:'source'
            FROM public.personal_trial_writer""", **ids)
        check(not state['enabled'] and done == 't', 'Refusing an unrelated or stale restore')
        return 'already_transferred'
    if state['enabled']:
        current = status(source)
        check(current['paused'] and not current['blocker'] and (current['current'] or current['sealed']),
              'Trial must be paused and reconciled: ' + (current['blocker'] or 'writer not ready'))
        # Preflight before creating a target marker. The seal transaction
        # checks quiescence again after reservation to close the race.
        check(query(source, QUIET + 'SELECT system_identifier FROM pg_control_system()') == str(state['cluster']),
              'Cluster mismatch')
    if not state['reserved']:
        check(state['enabled'] and current['current'], 'A sealed move requires its original target')
    # The same private object roots stay in place during the DB transfer.
    # Hold their writer locks across the dump, cutover and any resume check.
    audit = runpy.run_path(str(Path(__file__).with_name('transfer_objects.py')))['audit']
    with audit(objects, query, source if state['enabled'] else target, versioned) as verify:
        return _handoff(source, target, state, ids, verify)


def _handoff(source, target, state, ids, verify):
    destination = target['PGDATABASE']
    if not state['reserved']:
        query(target, OFFLINE + """
            DO $$ BEGIN
                IF EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                    WHERE n.nspname !~ '^pg_' AND n.nspname<>'information_schema')
                  OR EXISTS(SELECT FROM pg_namespace WHERE nspname !~ '^pg_'
                            AND nspname NOT IN ('information_schema','public'))
                  OR EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
                            WHERE n.nspname='public') THEN
                    RAISE EXCEPTION 'new empty target required';
                END IF;
            END $$;
            CREATE TABLE public.personal_transfer_in_progress(
               singleton boolean PRIMARY KEY DEFAULT true CHECK(singleton),
               origin bigint NOT NULL, destination bigint NOT NULL, seal uuid NOT NULL,
               facts text CHECK(facts ~ '^[a-f0-9]{64}$'));
            INSERT INTO public.personal_transfer_in_progress(origin,destination,seal)
                VALUES(:old,:new,:'seal'::uuid)""", seal=uuid.uuid4(), **ids)
    seal = query(target, OFFLINE + """
        SELECT seal FROM public.personal_transfer_in_progress
        WHERE origin=:old AND destination=:new""", **ids)
    check(str(uuid.UUID(seal)) == seal, 'Target identity mismatch')
    ids['seal'] = seal
    if state['enabled']:
        frozen = query(source, QUIET + """
            UPDATE public.personal_trial_writer w
               SET successor_name=:'target',successor_db=:new,seal=:'seal'::uuid
             WHERE w.bound_name=current_database() AND w.bound_db=:old AND w.bound_table=w.tableoid
               AND EXISTS(SELECT FROM pg_database WHERE datname=:'target' AND oid=:new)
               AND (public.personal_writer_current() OR
                    (w.seal=:'seal'::uuid AND successor_db=:new AND successor_name=:'target'))
            RETURNING true""", **ids)
        check(frozen == 't', 'Source is already sealed for a different transfer')
    if not state['installed']:
        check(state['enabled'], 'Lost staged data after source closure')
        with tempfile.TemporaryDirectory(prefix='oa-transfer-') as tmp:
            archive = str(Path(tmp) / 'sealed.dump')
            run(source, 'pg_dump', '-w', '-Fc', '-f', archive, timeout=600)
            run(target, 'pg_restore', '-w', '--exit-on-error', '--single-transaction',
                '-d', destination, archive, timeout=600)
    check(query(target, QUIET + """
        SELECT count(*) FROM public.personal_trial_writer
         WHERE bound_name=:'source' AND bound_db=:old AND successor_db=:new
           AND successor_name=current_database() AND seal=:'seal'::uuid""", **ids) == '1',
          'Restored writer does not match the transfer')
    if state['enabled']:
        # No process is evicted. If another session appeared, leave both
        # writers fenced, and let the operator retry after it disconnects.
        fingerprint = query(source, QUIET + FACTS + "SELECT pg_temp.personal_state()")
        check(re.fullmatch('[0-9a-f]{64}',fingerprint), 'Missing sealed fingerprint')
        verified = query(target, QUIET + FACTS + """
            UPDATE public.personal_transfer_in_progress SET facts=:'fingerprint'
              WHERE seal=:'seal'::uuid AND origin=:old AND destination=:new
                AND pg_temp.personal_state()=:'fingerprint' AND (facts IS NULL OR facts=:'fingerprint')
              RETURNING true""", fingerprint=fingerprint, **ids)
        check(verified=='t', 'Source and restored facts differ. Both remain fenced.')
        check(query(source, QUIET + """
            SELECT count(*) FROM public.personal_trial_writer
             WHERE seal=:'seal'::uuid AND successor_db=:new AND bound_db=:old""", **ids)=='1',
              'Source seal changed')
        verify(target)
        # PostgreSQL cannot disallow new connections from inside that same
        # database. The verified, still-quarantined target does the close.
        query(target, QUIET + """
            SELECT set_config('orange.old_writer', :'old', true);
            DO $$ DECLARE old_oid oid := current_setting('orange.old_writer')::oid;
            BEGIN
                IF EXISTS(SELECT FROM pg_stat_activity WHERE datid=old_oid)
                  OR EXISTS(SELECT FROM pg_prepared_xacts p JOIN pg_database d ON d.datname=p.database
                            WHERE d.oid=old_oid)
                  OR NOT EXISTS(SELECT FROM public.personal_trial_writer w JOIN pg_database d
                                ON d.oid=w.bound_db AND d.datname=w.bound_name
                                WHERE d.oid=old_oid AND w.seal IS NOT NULL AND d.datallowconn)
                THEN RAISE EXCEPTION 'source identity or sessions changed'; END IF;
            END $$;
            ALTER DATABASE :"source" ALLOW_CONNECTIONS false""", **ids)
    verify(target)
    result = query(target, QUIET + FACTS + """
        WITH switched AS (
            UPDATE public.personal_trial_writer w SET
                previous_db=w.bound_db, previous_name=w.bound_name,
                bound_db=:new,bound_name=current_database(),bound_table=w.tableoid,
                generation=w.seal,seal=NULL,successor_name=NULL,successor_db=NULL
            WHERE w.seal=:'seal'::uuid AND w.successor_db=:new AND w.successor_name=current_database()
              AND EXISTS(SELECT FROM public.personal_transfer_in_progress
                         WHERE origin=:old AND destination=:new AND seal=w.seal AND facts=pg_temp.personal_state())
              AND w.bound_name=:'source' AND w.bound_db=:old
              AND EXISTS(SELECT FROM pg_database WHERE oid=:old AND datname=:'source' AND NOT datallowconn)
              AND EXISTS(SELECT FROM pg_database WHERE oid=:new AND datname=current_database())
              AND NOT EXISTS(SELECT FROM pg_stat_activity WHERE datid=:old)
              AND NOT EXISTS(SELECT FROM pg_prepared_xacts WHERE database=:'source')
            RETURNING true
        ) SELECT set_config('orange.switched', count(*)::text,true) FROM switched;
        DO $$ BEGIN
            IF current_setting('orange.switched')<>'1' THEN RAISE EXCEPTION 'writer still live'; END IF;
        END $$;
        DROP TABLE public.personal_transfer_in_progress;
        SELECT public.personal_writer_current()""", **ids)
    check(result.splitlines() == ['1', 't'], 'Could not verify new authority')
    return 'transferred_paused'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--source-url-file', type=Path, required=True)
    parser.add_argument('--target-url-file', type=Path)
    parser.add_argument('--object-root', type=Path, action='append', default=[],
                        help='Existing private local object directory, once per registered root')
    parser.add_argument('--s3-config', type=Path, action='append', default=[],
                        help='Private S3 registration with read-only credentials, once per versioned root')
    parser.add_argument('--transfer', action='store_true', help='Seal source, copy and disable source connections')
    args = parser.parse_args()
    if bool(args.target_url_file) != args.transfer or ((args.object_root or args.s3_config) and not args.transfer):
        parser.error('Both --transfer and --target-url-file are required for a move')
    os.umask(0o077)
    try:
        source = connection(args.source_url_file)
        result = (dict(state=move(source, connection(args.target_url_file), args.object_root, args.s3_config)) if args.transfer
                  else status(source))
        print(json.dumps(result))
    except (OSError, ValueError, subprocess.TimeoutExpired) as exc:
        raise SystemExit(str(exc) if isinstance(exc, ValueError) else 'Offline operation unavailable') from None
