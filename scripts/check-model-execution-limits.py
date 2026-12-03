#!/usr/bin/env python3.12
"""Verify cross-payer model concurrency, tenant ceilings and a populated schema-95 upgrade on real local gateways."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
import sys

from owned_postgres import database
from verified_platform_archive import binaries,unpack_archive

ROOT=Path(__file__).resolve().parents[1]

def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--installed",action="store_true",help="Start current gateways only from the verified archive")
    previous=cli.add_mutually_exclusive_group(required=True)
    previous.add_argument("--prior",type=Path,help="Actual earlier schema-95 native platform archive")
    previous.add_argument("--prior-bin-directory",type=Path,help="Explicit original source-built gateway")
    cli.add_argument("--prior-sha256")
    args=cli.parse_args()
    if bool(args.prior)!=bool(args.prior_sha256):cli.error("The original archive must have its recorded SHA-256")
    private=args.environment.resolve(strict=True)
    with ExitStack() as stack:
        old=stack.enter_context(unpack_archive(args.prior.resolve(strict=True),args.prior_sha256))/"bin" if args.prior else args.prior_bin_directory.resolve(strict=True)
        _,url=stack.enter_context(database(private/"database-url","orange_worker_suite_"))
        _,historic=stack.enter_context(database(private/"database-url","orange_model_limit_old_"))
        env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
        env.update(CARGO_NET_OFFLINE="true",ORANGE_TEST_DATABASE_URL=url,ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
                   ORANGE_MODEL_EXECUTION_LIMIT_TEST="1",ORANGE_SUBJECT_OLD_DATABASE=historic,ORANGE_SUBJECT_OLD_GATEWAY=str(old/"orange-worker-gateway"))
        if args.installed:
            env["ORANGE_BUYER_DISPATCH_GATEWAY"]=str(stack.enter_context(binaries(None))/"orange-worker-gateway")
        run=subprocess.run([sys.executable,"scripts/check-worker-session.py"],cwd=ROOT,env=env,
                           stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1700)
        print(run.stdout,flush=True);run.check_returncode()
        for fact in ("model_user_slots: payers=3 user_limit=2 unknown_occupied=1 unrelated_served=1 original_holds=3 auxiliary_purposes=2",
                     "model_org_slots: organization_limit=10 configured_owner_limit=20 unknown_occupied=9 unrelated_served=1",
                     "model_limit_upgrade: old_schema=95 attributed=3 unattributed=1 excess_offers=0","3 passed; 0 failed"):
            assert fact in run.stdout,fact
        if args.installed:assert run.stdout.count("installed_buyer_gate_verified")==4
    print(json.dumps(dict(user_limit=2,organization_limit=10,legacy_occupied=1,historical_attributed=3,excess_offers=0,
                          tested_payers=3,original_user_holds=3,auxiliary_purposes=2,installed=args.installed,physical_model_loaded=False)),flush=True)

if __name__=="__main__":main()
