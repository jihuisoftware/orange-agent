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
    cmd=[exe,'-X','-A','-t','-q','-w','-v','ON_ERROR_STOP=1','-v','VERBOSITY=sqlstate']
    for key,value in parameters.items():
        cmd+=['-v',key+'='+str(value)]
    # Never include the database password in the command or a child exception.
    transaction="""BEGIN;
    SET LOCAL search_path=pg_catalog,public;
    SELECT pg_advisory_xact_lock(hashtextextended('personal-trial-operator',84));
    DO $$ BEGIN
        IF EXISTS (SELECT FROM public.nodes WHERE environment<>'dev') OR
           NOT EXISTS(SELECT FROM public._sqlx_migrations WHERE version=150 AND success) OR NOT public.personal_writer_current() THEN
            RAISE EXCEPTION 'Only migrated isolated development nodes may participate';
        END IF;
    END $$;
    """+sql+";\nCOMMIT;\n"
    result=subprocess.run(cmd,env=connection(path),input=transaction,text=True,stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE,timeout=20)
    if result.returncode:
        state=re.search(r'(?m)^ERROR:\s+([A-Z0-9]{5})\s*$',result.stderr)
        code=state.group(1) if state else 'unavailable'
        raise ValueError(f'Trial action refused ({code}). Verify development database, parties, window and limits.')
    lines=result.stdout.strip().splitlines()
    if len(lines)!=1:
        raise ValueError('No eligible record. Check the existing trial or invitation before retrying.')
    return json.loads(lines[0])


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--database-url-file',type=Path,required=True)
    verbs=p.add_subparsers(dest='action',required=True)
    region=verbs.add_parser('region',help='Fence a processing region in this isolated pilot')
    region.add_argument('id',choices=('us','jp','cn','hk'))
    region.add_argument('state',choices=('pause','resume'))
    region.add_argument('--epoch',type=amount(10**12),required=True)
    create=verbs.add_parser('start')
    create.add_argument('--days',type=amount(90),default=14)
    create.add_argument('--sandbox-funds',action='store_true',help='Allow selected offers to spend test purchases and confirmed earnings in this isolated trial only')
    invite=verbs.add_parser('invite')
    invite.add_argument('--buyer',required=True,type=identifier)
    invite.add_argument('--node',required=True,type=identifier)
    invite.add_argument('--max-jobs',type=amount(100000),required=True)
    invite.add_argument('--max-credits',type=lambda raw:0 if raw=="0" else amount(10**12)(raw),required=True)
    invite.add_argument('--hours',type=amount(2160),required=True)
    invite.add_argument('--invite-id',type=uuid.UUID)
    listing=verbs.add_parser('list-node')
    listing.add_argument('--node',required=True,type=identifier)
    listing.add_argument('--provider',required=True,type=identifier)
    listing.add_argument('--max-jobs',type=amount(100000),required=True)
    listing.add_argument('--max-credits',type=lambda raw:0 if raw=="0" else amount(10**12)(raw),required=True)
    listing.add_argument('--hours',type=amount(2160),required=True)
    for source in (invite,listing):
        source.add_argument('--price-version',type=identifier)
        source.add_argument('--peak-price',type=identifier)
        source.add_argument('--approve-free',action='store_true')
    verbs.add_parser('unlist').add_argument('id',type=uuid.UUID)
    withdraw=verbs.add_parser('withdraw')
    withdraw.add_argument('id',type=uuid.UUID)
    for name in ['pause','resume','status','report']:verbs.add_parser(name)
    a=p.parse_args()
    path=a.database_url_file
    if a.action in ('list-node','invite'):
        if a.peak_price and (not a.price_version or a.approve_free or a.peak_price==a.price_version):
            p.error('Automatic prices require two distinct paid price versions')
        if a.approve_free!=(a.max_credits==0) or (a.approve_free and not a.price_version):
            p.error('Free access requires --approve-free, --price-version and --max-credits 0')
    if a.action=='start':
        result=operate(path,"""INSERT INTO personal_trial(started_at,ends_at,sandbox_funds)
           SELECT transaction_timestamp(),transaction_timestamp()+:'days'::int*interval '1 day',:'mixed'::boolean
           WHERE NOT EXISTS(SELECT FROM jobs WHERE settlement_state='pending')
           ON CONFLICT DO NOTHING RETURNING to_jsonb(personal_trial)""",days=a.days,mixed=str(a.sandbox_funds).lower())
    elif a.action=='region':
        result=operate(path,"""UPDATE personal_regions SET accepting=:'accept'::boolean
           WHERE region_id=:'id' AND epoch=:'epoch'::bigint AND accepting<>:'accept'::boolean
             AND EXISTS(SELECT FROM personal_trial WHERE ends_at>clock_timestamp())
           RETURNING to_jsonb(personal_regions)""",id=a.id,epoch=a.epoch,accept=str(a.state=='resume').lower())
    elif a.action=='invite':
        result=operate(path,"""INSERT INTO personal_invites(invite_id,buyer,provider,node_id,not_before,expires_at,max_jobs,max_credits,price_pin,allow_free,peak_price)
          SELECT :'id'::uuid,:'buyer',n.owner_id,n.node_id,transaction_timestamp(),
            least(t.ends_at,transaction_timestamp()+:'hours'::int*interval '1 hour'),:'jobs'::int,:'credits'::bigint,nullif(:'price',''),:'free'::boolean,nullif(:'peak','')
          FROM personal_trial t CROSS JOIN nodes n JOIN users u ON u.personal_owner_id=n.owner_id AND u.active
          JOIN users b ON b.personal_owner_id=:'buyer' AND b.active
          WHERE n.node_id=:'node' AND NOT t.paused AND t.ends_at>clock_timestamp() AND n.environment='dev'
          ON CONFLICT DO NOTHING RETURNING to_jsonb(personal_invites)""",id=a.invite_id or uuid.uuid4(),
          buyer=a.buyer,node=a.node,hours=a.hours,jobs=a.max_jobs,credits=a.max_credits,price=a.price_version or "",peak=a.peak_price or "",free=str(a.approve_free).lower())
    elif a.action=='list-node':
        result=operate(path,"""INSERT INTO personal_listings(listing_id,node_id,provider,begins,ends,max_jobs,max_credits,price_pin,allow_free,peak_price)
            SELECT gen_random_uuid(),n.node_id,n.owner_id,transaction_timestamp(),
            least(t.ends_at,transaction_timestamp()+:'hours'::int*interval '1 hour'),:'jobs'::int,:'credits'::bigint,nullif(:'price',''),:'free'::boolean,nullif(:'peak','')
            FROM personal_trial t CROSS JOIN nodes n JOIN users u ON u.personal_owner_id=n.owner_id AND u.active
            WHERE n.node_id=:'node' AND n.owner_id=:'provider' AND n.environment='dev'
              AND t.ends_at>clock_timestamp() AND NOT t.paused
            ON CONFLICT DO NOTHING RETURNING to_jsonb(personal_listings)""",node=a.node,provider=a.provider,
            hours=a.hours,jobs=a.max_jobs,credits=a.max_credits,price=a.price_version or "",peak=a.peak_price or "",free=str(a.approve_free).lower())
    elif a.action=='unlist':
        result=operate(path,"""UPDATE personal_listings SET stopped=coalesce(stopped,clock_timestamp())
            WHERE listing_id=:'id'::uuid RETURNING to_jsonb(personal_listings)""",id=a.id)
    elif a.action=='withdraw':
        result=operate(path,"""UPDATE personal_invites SET revoked_at=coalesce(revoked_at,clock_timestamp())
            WHERE invite_id=:'id'::uuid RETURNING to_jsonb(personal_invites)""",id=a.id)
    elif a.action=='report':
        result=operate(path,"""WITH totals AS (
            SELECT j.job_id,j.owner_id,j.execution_state,j.settlement_state,h.charge,coalesce(s.platform_fee,0) fee,
            coalesce(s.provider_pending,0) earned,
            CASE WHEN j.execution_state='succeeded' AND j.settlement_state='settled'
              THEN coalesce(x.verified,false) ELSE coalesce(h.charge,0)=0 AND coalesce(s.charge,0)=0 END checked,
            (SELECT count(*) FROM worker_execution_attempts a WHERE a.job_id=j.job_id) attempts,
            (SELECT count(*) FROM personal_delivery_reviews r WHERE r.job_id=j.job_id AND NOT EXISTS
              (SELECT FROM personal_review_closures x WHERE x.job_id=r.job_id)) unresolved
            FROM personal_trial_holds h JOIN jobs j USING(job_id) LEFT JOIN job_settlements s USING(job_id) LEFT JOIN personal_trial_receipts x USING(job_id)
        ) SELECT jsonb_build_object('tasks',count(*),'buyers',count(DISTINCT owner_id),
            'repeat_buyers',(SELECT count(*) FROM (SELECT owner_id FROM totals GROUP BY owner_id HAVING count(*)>1) r),
            'settled',count(*) FILTER(WHERE settlement_state='settled'),
            'delivered',count(*) FILTER(WHERE execution_state='succeeded' AND settlement_state='settled'),
            'cancelled',count(*) FILTER(WHERE execution_state='cancelled'),
            'failed',count(*) FILTER(WHERE execution_state='failed'),
            'pending',count(*) FILTER(WHERE settlement_state='pending'),
            'released',count(*) FILTER(WHERE settlement_state='reversed'),
            'completion_ratio',round(count(*) FILTER(WHERE execution_state='succeeded' AND settlement_state='settled')::numeric/nullif(count(*),0),4),
            'test_credits',coalesce(sum(charge),0)::text,'provider_pending',coalesce(sum(earned),0)::text,
            'platform_fee',coalesce(sum(fee),0)::text,'reconciled',coalesce(bool_and(checked),true) AND coalesce(sum(charge),0)=coalesce(sum(earned+fee),0),
            'unmatched_receipts',count(*) FILTER(WHERE NOT checked),
            'resolved_reviews',(SELECT count(*) FROM personal_review_closures WHERE action='resolved'),
            'contested_reviews',(SELECT count(*) FROM personal_review_dialogue WHERE evidence->>'state'='contested'),
            'attempts',coalesce(sum(attempts),0),'open_reviews',coalesce(sum(unresolved),0),
            'actual_unit_cost',null,'physical_gpu_utilization',null) FROM totals""")
    elif a.action=='status':
        result=operate(path,"""SELECT jsonb_build_object('trial',(SELECT to_jsonb(t) FROM personal_trial t),
         'regions',(SELECT jsonb_agg(to_jsonb(g) ORDER BY region_id) FROM personal_regions g),
         'listings',coalesce((SELECT jsonb_agg(to_jsonb(l) ORDER BY begins DESC) FROM personal_listings l),'[]'::jsonb),
         'invites',coalesce((SELECT jsonb_agg(to_jsonb(i) ORDER BY not_before DESC) FROM personal_invites i),'[]'::jsonb))""")
    else:
        result=operate(path,"""UPDATE personal_trial SET paused=:'paused'::boolean
           WHERE ends_at>clock_timestamp() RETURNING to_jsonb(personal_trial)""",paused=a.action=='pause')
    print(json.dumps(result,ensure_ascii=False))


if __name__=='__main__':
    try:main()
    except ValueError as error:raise SystemExit(str(error)) from None
