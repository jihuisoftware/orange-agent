#!/usr/bin/env python3.12
"""Verify attempt history over real HTTP and mTLS on a disposable PostgreSQL database."""
import argparse
from contextlib import ExitStack
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
CASE="input_cases::attempt_history::three_real_offers_remain_scoped_after_reconnect_deletion_and_membership_revocation"


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment",type=Path,default=ROOT/".local")
    parser.add_argument("--bin-directory",type=Path,help="Source-built binaries; default uses the verified package for this checkout")
    args=parser.parse_args()
    private=args.environment.resolve(strict=True)
    with ExitStack() as stack:
        bin_dir=stack.enter_context(binaries(args.bin_directory))
        _,url=stack.enter_context(database(private/"database-url","orange_attempt_history_"))
        storage=stack.enter_context(tempfile.TemporaryDirectory())
        identity=private/"identity/user-config.json"
        config=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_USER_BIND="127.0.0.1:0",
                    ORANGE_ARTIFACT_ROOT=storage,ORANGE_USER_CONFIG_FILE=str(identity))
        origin=stack.enter_context(listening(bin_dir/"orange-user-api",config,"User API"))
        env={k:v for k,v in os.environ.items() if not k.startswith("ORANGE_")}
        env.update(CARGO_NET_OFFLINE="true",ORANGE_OWNED_ATTEMPTS_TEST="1",ORANGE_TEST_DATABASE_URL=url,
                   ORANGE_TEST_USER_CONFIG_FILE=str(identity),ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"),
                   ORANGE_TEST_ATTEMPT_API=origin)
        result=subprocess.run([sys.executable,"scripts/check-worker-session.py"],cwd=ROOT,env=env,stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT,text=True,timeout=1200)
        print(result.stdout,flush=True);result.check_returncode()
        if CASE+" ... ok" not in result.stdout or "test result: ok. 1 passed; 0 failed" not in result.stdout:
            raise ValueError("Required live history case missing")
    print("PASS ordered real Worker attempts, original submitter, content minimization, deletion and revocation",flush=True)


if __name__=="__main__":main()
