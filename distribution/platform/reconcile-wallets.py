#!/usr/bin/env python3
"""Compare wallet balances to immutable postings on an explicitly selected loopback database."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from urllib.parse import unquote, urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--database-url-file", type=Path, required=True)
    parser.add_argument("--include-pending-jobs",action="store_true",help="Also reconcile open Job reservations in the same read-only snapshot")
    args = parser.parse_args()
    url = urlsplit(args.database_url_file.read_text().strip())
    if (url.scheme not in {"postgres", "postgresql"} or url.hostname not in {"localhost", "127.0.0.1", "::1"}
            or not url.username or not url.path.strip("/") or url.query or url.fragment):
        raise ValueError("An explicit local PostgreSQL database is required")
    env = {key: value for key, value in os.environ.items() if not key.startswith("PG")}
    env.update(PGHOST=url.hostname, PGPORT=str(url.port or 5432), PGUSER=unquote(url.username),
               PGPASSWORD=unquote(url.password or ""), PGDATABASE=unquote(url.path[1:]), PGCONNECT_TIMEOUT="5",
               PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=60000 -c search_path=pg_catalog,public")
    psql = shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
    directory = Path(__file__).resolve().parent / "sql"
    queries = [(directory / "reconcile-wallets.sql").read_text()]
    if args.include_pending_jobs:
        queries.append((directory / "reconcile-pending-jobs.sql").read_text())
    batch = "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n" + "\n".join(queries) + "\nCOMMIT;"
    result = subprocess.run([psql, "-X", "-w", "-qAt", "-v", "ON_ERROR_STOP=1", "-f", "-"],
                            input=batch, env=env, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError("Database reconciliation query failed")
    lines = result.stdout.splitlines()
    if len(lines) != len(queries):
        raise ValueError("Unexpected reconciliation response")
    report = json.loads(lines[0])
    mismatched = bool(report["affected_owners"] or report["unbalanced_transactions"])
    if args.include_pending_jobs:
        jobs = json.loads(lines[1])
        mismatch_fields = ("budget_hold_mismatches", "quote_or_owner_mismatches", "submission_receipt_mismatches",
                           "missing_reservations", "reservation_posting_mismatches", "premature_terminal_postings")
        if set(jobs) != {"observed_pending_jobs", *mismatch_fields} or any(type(n) is not int or n<0 for n in jobs.values()):
            raise ValueError("Unexpected pending Job reconciliation response")
        report["pending_jobs"] = jobs
        mismatched |= any(jobs[k] for k in mismatch_fields)
    print(json.dumps(report,sort_keys=True))
    return 2 if mismatched else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError):
        sys.exit("Unable to complete read-only wallet reconciliation. Check local configuration and table access.")
