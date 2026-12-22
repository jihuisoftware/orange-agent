#!/usr/bin/env python3.12
"""Run fair Worker dispatch, quota and schema-92 compatibility checks on isolated local PostgreSQL databases."""
import argparse
from contextlib import nullcontext
import json
import os
from pathlib import Path
import subprocess
import sys

from owned_postgres import database
from verified_platform_archive import binaries, unpack_archive

ROOT = Path(__file__).resolve().parents[1]


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment", type=Path, default=ROOT / ".local")
    cli.add_argument("--prior", type=Path, required=True)
    cli.add_argument("--prior-sha256", required=True)
    cli.add_argument("--installed", action="store_true", help="Exercise the verified current release binaries")
    args = cli.parse_args()
    source = args.environment.resolve(strict=True) / "database-url"
    env = {key: value for key, value in os.environ.items() if not key.startswith("ORANGE_")}
    with (unpack_archive(args.prior.resolve(strict=True), args.prior_sha256) as prior,
          binaries(None) if args.installed else nullcontext(None) as programs,
          database(source, "orange_prestart_") as (_, url),
          database(source, "orange_dispatch_old_") as (_, old_url)):
        manifest = json.loads((prior / "manifest.json").read_bytes())
        if manifest["source"] != "8361384ce06d93a23eee942d9605b93175e1fa8f":
            raise ValueError("The verified schema-92 regional placement release is required")
        env.update(ORANGE_TEST_DATABASE_URL=url, ORANGE_DISPATCH_OLD_DATABASE=old_url,
                   ORANGE_DISPATCH_OLD_GATEWAY=str(prior / "bin/orange-worker-gateway"),
                   ORANGE_FAIR_DISPATCH_TEST="1", CARGO_NET_OFFLINE="true")
        if programs:
            env["ORANGE_PRESTART_INSTALLED_BIN"] = str(programs)
        process = subprocess.run([sys.executable, "scripts/check-worker-session.py"], cwd=ROOT, env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=1500)
        print(process.stdout, flush=True)
        process.check_returncode()
        assert "test result: ok. 3 passed; 0 failed" in process.stdout
        assert "schema92_gateway_after_quota: migrated_occupied=3 default_limit=2 denied_extra=1 unique_holds=4" in process.stdout
        if programs:
            assert process.stdout.count("installed_prestart_gateway_stopped") == 3
    print(json.dumps(dict(prior_package_sha256=args.prior_sha256, current_installed=args.installed,
                          measured_old_occupancy=3, default_owner_limit=2, physical_model_loaded=False)))


if __name__ == "__main__":
    main()
