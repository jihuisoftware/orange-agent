#!/usr/bin/env python3.12
"""Verify a 139 → 143 upgrade and repeat migration using the actual local user APIs."""
import argparse
import hashlib
import os
from pathlib import Path
import runpy
import subprocess

from owned_postgres import database

ROOT = Path(__file__).resolve().parents[1]
PREVIOUS_SHA = "dba6bee657745c3f38db57f01059169c31ec6c2651d82d5348289f5bf2c2d60e"


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for name in ('previous','candidate','database-url-file'):
        parser.add_argument('--'+name,type=Path,required=True)
    args=parser.parse_args()
    if not __debug__:
        raise RuntimeError('Assertions required')
    with args.previous.open('rb') as exe:
        if hashlib.file_digest(exe,'sha256').hexdigest()!=PREVIOUS_SHA:
            raise ValueError('Use the pinned development binary from 6ab6945')
    with database(args.database_url_file,'orange_trial_') as (_,url):
        env=dict(PATH=os.defpath,ORANGE_ENV='development',DATABASE_URL=url)
        def migrate(api):
            subprocess.run([api.resolve(strict=True),'--migrate-development'],env=env,check=True,timeout=90)
        helper=runpy.run_path(str(ROOT/'scripts/check-personal-media.py'))
        sql=helper['H']['database_client'](url)
        migrate(args.previous)
        assert sql('SELECT max(version) FROM _sqlx_migrations')=='139'
        helper['foreign_grant'](sql)
        history="SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=139 AND success ORDER BY version"
        grants='SELECT grant_id,desktop_scope,revoked FROM personal_job_grants ORDER BY grant_id'
        before=sql(history),sql(grants)
        assert len(before[0].splitlines())==129 and '|media:manage|f' in before[1]
        for _ in range(2):
            migrate(args.candidate)
            assert sql("SELECT count(*),max(version) FROM _sqlx_migrations WHERE success")=='133|143'
            assert (sql(history),sql(grants))==before
            assert sql("SELECT count(*) FROM personal_review_dialogue")=='0'
            assert sql("SELECT count(*) FROM personal_job_grants WHERE desktop_scope='delivery:review'")=='0'
            assert sql("SELECT count(*) FROM ledger_transactions")=='0'
        print('PASS schema 139 to 143, original 129 checksums and existing grant unchanged, repeat safe, no new ledger entries')


if __name__=='__main__':
    main()
