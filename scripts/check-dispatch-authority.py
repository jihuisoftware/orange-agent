#!/usr/bin/env python3.12
"""Confirm that unrelated buyers retain service when earlier submitters lose their current authority."""
import argparse
from contextlib import nullcontext
import os
from pathlib import Path
import subprocess
import sys

from owned_postgres import database
from verified_platform_archive import binaries

ROOT = Path(__file__).resolve().parents[1]


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment", type=Path, default=ROOT / ".local")
    cli.add_argument("--input-authority", action="store_true", help="Exercise original input pins, resource permissions and current authorization versions")
    select = cli.add_mutually_exclusive_group()
    select.add_argument("--installed", action="store_true")
    select.add_argument("--bin-directory", type=Path)
    args = cli.parse_args()
    private = args.environment.resolve(strict=True)
    env = {k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_", "STRIPE_"))}
    selected = binaries(None) if args.installed else nullcontext(args.bin_directory)
    with selected as programs, database(private/"database-url", "orange_worker_suite_") as (_, url):
        env.update(ORANGE_TEST_DATABASE_URL=url, ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
                   ORANGE_BUYER_DISPATCH_TEST="1", CARGO_NET_OFFLINE="true")
        if args.input_authority:env["ORANGE_INPUT_DISPATCH_TEST"]="1"
        if programs:
            env["ORANGE_BUYER_DISPATCH_GATEWAY"]=str((programs/"orange-worker-gateway").resolve(strict=True))
        result=subprocess.run([sys.executable,"scripts/check-worker-session.py"],cwd=ROOT,env=env,
                              stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1500)
        print(result.stdout,flush=True)
        result.check_returncode()
        assert "test result: ok. 1 passed; 0 failed" in result.stdout
        if args.input_authority:
            assert "input_dispatch: unavailable=4 unaffected=2 restored_lease=1 starts_after_input_revocation=0" in result.stdout
        else:assert "buyer_dispatch: withheld_before_offer=4 admitted_unrelated=1 restored_original=1 starts_after_revocation=0" in result.stdout
        if programs:assert "installed_buyer_gate_verified" in result.stdout
    print("PASS current buyer authority and unaffected tenant dispatch without inference")


if __name__=="__main__":
    main()
