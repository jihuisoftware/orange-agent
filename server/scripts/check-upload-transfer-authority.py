#!/usr/bin/env python3.12
"""Check actual private output Gateway identity and provider expiry without loading a model."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path,help="Explicit native binaries; default uses the verified current platform archive")
    cli.add_argument("--section",choices=("node","signed","all"),default="all")
    args=cli.parse_args();private=args.environment.resolve(strict=True)
    env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
    env.update(CARGO_NET_OFFLINE="true",ORANGE_TEST_DATABASE_URL_FILE=str(private/"database-url"),ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"))
    def check(argv,settings,markers):
        result=subprocess.run([sys.executable,*argv],cwd=ROOT,env=settings,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=2000)
        print(result.stdout,flush=True);result.check_returncode()
        assert all(marker in result.stdout for marker in markers)
    with binaries(args.bin_directory) as programs:
        api=programs/"orange-user-api"
        if args.section in ("node","all"):
            check(["scripts/check-worker-session.py"],dict(env,ORANGE_SCOPED_OUTPUT_TEST="1",ORANGE_SCOPED_OUTPUT_API=str(api)),[
                "native_output_api_verified","node_upload_quota: refused_commits=0 payer_slots_used=0 accepted_commits=1 replay_extra_commits=0",
                "upload_snapshot: superseded=40001 duplicate_writers=0 original_published=1","2 passed; 0 failed"])
        if args.section in ("signed","all"):
            check(["scripts/check-s3-source.py","--weed-binary",private/"seaweedfs/weed","--artifact-versions","--artifact-backend-api",api,
                  "--database-url-file",private/"database-url","--identity-config",private/"identity/user-config.json","--direct-upload",
                  "--direct-upload-expiry","--scoped-upload-limit"],env,[
                  "PASS API-issued five-minute PUT expired on the real clock",
                  "PASS scoped direct admission retained through confirmation, actual signed expiry and one original retry grant"])
    print("PASS upload transfer authority "+args.section,flush=True)

if __name__=="__main__":main()
