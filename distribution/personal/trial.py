#!/usr/bin/env python3
"""Manage an explicitly isolated loopback pilot. This tool cannot create or fund wallets."""
import argparse
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
from urllib.parse import unquote, urlsplit
import uuid


def identifier(raw):
    if not re.fullmatch(r'[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,127}',raw):
        raise argparse.ArgumentTypeError('Invalid personal identifier')
    return raw


def amount(maximum):
    def parse(raw):
        if not re.fullmatch('[1-9][0-9]{0,12}',raw) or int(raw)>maximum:
            raise argparse.ArgumentTypeError(f'Expected 1 through {maximum}')
        return int(raw)
    return parse


def connection(path):
    if path.is_symlink() or not path.is_file() or path.stat().st_mode&0o077 or path.stat().st_uid!=os.getuid():
        raise ValueError('Expected a private database URL file')
    uri=urlsplit(path.read_text().strip())
    name=unquote(uri.path[1:])
    if (uri.scheme not in ('postgres','postgresql') or uri.hostname not in ('127.0.0.1','::1')
            or not re.fullmatch(r'orange_trial_[a-z0-9_]{1,48}',name) or uri.query or uri.fragment):
        raise ValueError('Only an isolated orange_trial_* database on loopback is eligible')
    return dict(PATH=os.defpath,PGHOST=uri.hostname,PGPORT=str(uri.port or 5432),
                PGDATABASE=name,PGUSER=unquote(uri.username or ''),PGPASSWORD=unquote(uri.password or ''),
                PGCONNECT_TIMEOUT='5',PGOPTIONS='-c statement_timeout=10000 -c lock_timeout=4000')


def operate(path,sql,**parameters):
    exe=shutil.which('psql') or '/opt/homebrew/opt/postgresql@17/bin/psql'
    cmd=[exe,'-X','-A','-t','-q','-w','-v','ON_ERROR_STOP=1']
    for key,value in parameters.items():
        cmd+=['-v',key+'='+str(value)]
    # Never include the database password in the command or a child exception.
    transaction="""BEGIN;
    SET LOCAL search_path=pg_catalog,public;
    SELECT pg_advisory_xact_lock(hashtextextended('personal-trial-operator',84));
    DO $$ BEGIN
        IF EXISTS (SELECT FROM public.nodes WHERE environment<>'dev') OR
           NOT EXISTS(SELECT FROM public._sqlx_migrations WHERE version=138 AND success) THEN
            RAISE EXCEPTION 'Only migrated isolated development nodes may participate';
        END IF;
    END $$;
    """+sql+";\nCOMMIT;\n"
    result=subprocess.run(cmd,env=connection(path),input=transaction,text=True,stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE,timeout=20)
    if result.returncode:
        raise ValueError('Trial action refused. Verify development database, parties, window and limits.')
    lines=result.stdout.strip().splitlines()
    if len(lines)!=1:
        raise ValueError('No eligible record. Check the existing trial or invitation before retrying.')
    return json.loads(lines[0])


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--database-url-file',type=Path,required=True)
    verbs=p.add_subparsers(dest='action',required=True)
    create=verbs.add_parser('start')
    create.add_argument('--days',type=amount(90),default=14)
    invite=verbs.add_parser('invite')
    invite.add_argument('--buyer',required=True,type=identifier)
    invite.add_argument('--node',required=True,type=identifier)
    invite.add_argument('--max-jobs',type=amount(100000),required=True)
    invite.add_argument('--max-credits',type=amount(10**12),required=True)
    invite.add_argument('--hours',type=amount(2160),required=True)
    invite.add_argument('--invite-id',type=uuid.UUID)
    withdraw=verbs.add_parser('withdraw')
    withdraw.add_argument('id',type=uuid.UUID)
    for name in ['pause','resume','status']:verbs.add_parser(name)
    a=p.parse_args()
    path=a.database_url_file
    if a.action=='start':
        result=operate(path,"""INSERT INTO personal_trial(started_at,ends_at)
           SELECT transaction_timestamp(),transaction_timestamp()+:'days'::int*interval '1 day'
           WHERE NOT EXISTS(SELECT FROM jobs WHERE settlement_state='pending')
           ON CONFLICT DO NOTHING RETURNING to_jsonb(personal_trial)""",days=a.days)
    elif a.action=='invite':
        result=operate(path,"""INSERT INTO personal_invites(invite_id,buyer,provider,node_id,not_before,expires_at,max_jobs,max_credits)
          SELECT :'id'::uuid,:'buyer',n.owner_id,n.node_id,transaction_timestamp(),
            least(t.ends_at,transaction_timestamp()+:'hours'::int*interval '1 hour'),:'jobs'::int,:'credits'::bigint
          FROM personal_trial t CROSS JOIN nodes n JOIN users u ON u.personal_owner_id=n.owner_id AND u.active
          JOIN users b ON b.personal_owner_id=:'buyer' AND b.active
          WHERE n.node_id=:'node' AND NOT t.paused AND t.ends_at>clock_timestamp() AND n.environment='dev'
          ON CONFLICT DO NOTHING RETURNING to_jsonb(personal_invites)""",id=a.invite_id or uuid.uuid4(),
          buyer=a.buyer,node=a.node,hours=a.hours,jobs=a.max_jobs,credits=a.max_credits)
    elif a.action=='withdraw':
        result=operate(path,"""UPDATE personal_invites SET revoked_at=coalesce(revoked_at,clock_timestamp())
            WHERE invite_id=:'id'::uuid RETURNING to_jsonb(personal_invites)""",id=a.id)
    elif a.action=='status':
        result=operate(path,"""SELECT jsonb_build_object('trial',(SELECT to_jsonb(t) FROM personal_trial t),
         'invites',coalesce((SELECT jsonb_agg(to_jsonb(i) ORDER BY not_before DESC) FROM personal_invites i),'[]'::jsonb))""")
    else:
        result=operate(path,"""UPDATE personal_trial SET paused=:'paused'::boolean
           WHERE ends_at>clock_timestamp() RETURNING to_jsonb(personal_trial)""",paused=a.action=='pause')
    print(json.dumps(result,ensure_ascii=False))


if __name__=='__main__':
    try:main()
    except ValueError as error:raise SystemExit(str(error)) from None
