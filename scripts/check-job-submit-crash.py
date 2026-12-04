"""Exercise the HTTP submission barrier with actual terminated PostgreSQL sessions in a disposable local database."""
import argparse
import json
import re
import tempfile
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
    with database(private / "database-url", "orange_submit_crash_") as (_, url), tempfile.TemporaryDirectory(prefix="submission-boundary-") as tmp:
        receipt=Path(tmp)/"observed.json"
        env = {k:v for k,v in os.environ.items() if not k.startswith("ORANGE_")}
        env.update(ORANGE_SUBMIT_CRASH_RECEIPT=str(receipt),ORANGE_TEST_DATABASE_URL=url, ORANGE_SUBMIT_CRASH_TEST="1", CARGO_NET_OFFLINE="true",
                   ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
                   ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"))
        subprocess.run([sys.executable, ROOT/"scripts/check-worker-session.py"], cwd=ROOT, env=env, check=True)
        observed=json.loads(receipt.read_bytes())
        rollback=observed["rollback_facts"]
        assert [(r["timing"],r["action"],r["table"]) for r in rollback]==[
            ("BEFORE","UPDATE","wallets"),("AFTER","UPDATE","wallets"),("AFTER","UPDATE","budget_roots"),
            ("AFTER","INSERT","jobs"),("AFTER","INSERT","ledger_transactions"),("AFTER","INSERT","idempotency"),("AFTER","INSERT","outbox")]
        assert re.fullmatch(r"[0-9a-f]{64}",observed["baseline_sha256"]) and all(r["account_digest"]==observed["baseline_sha256"] and r["terminated"]==1 and r["http_status"]==503 for r in rollback)
        assert observed["baseline_sha256"]!=observed["committed_sha256"] and observed["changed_payload_status"]==409
        assert all(observed[k]==1 for k in ("jobs","reserve_transactions","queued_events","request_keys","recovered_queue_deliveries"))
        assert observed["wallet_reserved"]==observed["budget_reserved"]=="100"
        print(json.dumps(observed),flush=True)
    print("PASS actual submit crash windows and post-commit response loss on the owned development account")


if __name__=="__main__":
    main()
