#!/usr/bin/env python3.12
"""One private DB per personal Checkout test. Never use external credentials."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

from owned_postgres import database
from voucher_fixture import voucher_database

ROOT = Path(__file__).resolve().parents[1]


def main():
    if not __debug__:
        raise RuntimeError("Assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("--environment", type=Path, default=ROOT / ".local")
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument("--vouchers",action="store_true",help="Isolated USD sandbox and personal voucher redemption")
    mode.add_argument("--regional",action="store_true",help="Isolated regional catalogue and JPY checkout using a loopback merchant")
    args = parser.parse_args()
    private = args.environment.resolve(strict=True)
    cfg = private / "identity/user-config.json"
    profile = json.loads(cfg.read_bytes())
    assert profile["issuer"] == "http://127.0.0.1:44180/realms/orange-dev" and profile["environment"] == "dev"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("STRIPE_", "ORANGE_"))}
    env.update(CARGO_NET_OFFLINE="true", ORANGE_TEST_USER_CONFIG_FILE=str(cfg))
    test = "regional_catalog_and_yen_snapshot" if args.regional else "desktop_checkout_single_dispatch_receipt_and_revocation"
    if args.vouchers:
        test="personal_usd_voucher_is_atomic_and_owner_bound"
    prefix = "orange_personal_checkout_"
    target = voucher_database(prefix, env) if args.vouchers else database(private / "database-url", prefix)
    with target as (_, url):
        proc = subprocess.run(["cargo", "test", "-p", "orange-control-plane", "--locked", "--offline",
                               "--features", "integration-tests", "--test", "personal_checkout", test,
                               "--", "--exact", "--nocapture"], cwd=ROOT, env=dict(env, ORANGE_TEST_DATABASE_URL=url),
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=900)
        print(proc.stdout.replace(url, "[private database]"), flush=True)
        if proc.returncode:
            raise SystemExit(proc.returncode)
        assert "1 passed; 0 failed" in proc.stdout
        if args.vouchers:
            return
        if args.regional:
            assert "PERSONAL_STATEMENT cutoff=fixture claim=recovered currency=jpy gross=500 fee=15 net=485 purchased=9000 discrepancies=0" in proc.stdout
            assert "PERSONAL_DISPUTE forged=denied duplicate=ignored wrong_currency=paused verified=won other_owner=isolated credits=9000" in proc.stdout
            assert "PERSONAL_REFUND held=1800 released=1800 duplicate=original stale=denied merchant_dispatch=0" in proc.stdout
            assert "PERSONAL_REGIONS regions=6 unassigned=0 jpy_minor=500 posts=1 snapshot=true expired=denied" in proc.stdout
            return
        assert "personal_checkout: concurrent_posts=1 unknown_posts=1 forged_return_credit=0 credited_once=9000 revoked=denied" in proc.stdout


if __name__ == "__main__":
    main()
