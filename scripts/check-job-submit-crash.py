"""Exercise the HTTP submission barrier with actual terminated PostgreSQL sessions in a disposable local database."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

from owned_postgres import database

ROOT = Path(__file__).resolve().parents[1]


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment", type=Path, default=ROOT / ".local")
    private = cli.parse_args().environment.resolve(strict=True)
    with database(private / "database-url", "orange_submit_crash_") as (_, url):
        env = {k:v for k,v in os.environ.items() if not k.startswith("ORANGE_")}
        env.update(ORANGE_TEST_DATABASE_URL=url, ORANGE_SUBMIT_CRASH_TEST="1", CARGO_NET_OFFLINE="true",
                   ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
                   ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"))
        subprocess.run([sys.executable, ROOT/"scripts/check-worker-session.py"], cwd=ROOT, env=env, check=True)
    print("PASS actual submit crash windows and post-commit response loss on the owned development account")


if __name__=="__main__":
    main()
