#!/usr/bin/env python3
"""Compare wallet balances to immutable postings on an explicitly selected loopback database."""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import shutil
import subprocess
import sys
from urllib.parse import unquote, urlsplit


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    connection=parser.add_mutually_exclusive_group(required=True)
    connection.add_argument("--database-url-file", type=Path)
    connection.add_argument("--socket-dir",type=Path,help="Explicit private Unix socket directory owned by the current user")
    parser.add_argument("--database");parser.add_argument("--user");parser.add_argument("--port",type=int)
    parser.add_argument("--include-pending-jobs",action="store_true",help="Also reconcile open Job reservations in the same read-only snapshot")
    parser.add_argument("--worker-cutover", action="store_true",
                        help="Also check pending Jobs and whether the source Worker authority has drained before cutover")
    witness = parser.add_mutually_exclusive_group()
    witness.add_argument("--capture-merchant-witness", action="store_true", help="Print a physical database witness of sandbox merchant and ledger facts")
    witness.add_argument("--compare-merchant-witness", type=Path, metavar="FILE", help="Compare this fenced database with a trusted source witness")
    witness.add_argument("--capture-personal-key-witness",action="store_true",help="Capture both personal read-key registries and current grant status through the digest view")
    witness.add_argument("--compare-personal-key-witness",type=Path,metavar="FILE",help="Compare the target credential state against a trusted physical source")
    args = parser.parse_args()
    merchant_mode = args.capture_merchant_witness or args.compare_merchant_witness is not None
    key_mode = args.capture_personal_key_witness or args.compare_personal_key_witness is not None
    if (merchant_mode or key_mode) and (args.worker_cutover or args.include_pending_jobs):
        parser.error("Select either witness mode or balance/Worker reconciliation")
    check_jobs = args.include_pending_jobs or args.worker_cutover
    env = {key: value for key, value in os.environ.items() if not key.startswith("PG")}
    if args.socket_dir is not None:
        if (not hasattr(os,"getuid") or not all(re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}",v or "") for v in (args.database,args.user))
                or (args.port is not None and not 1<=args.port<=65535)):
            parser.error("--socket-dir requires a local database name, user and valid port")
        directory=args.socket_dir.resolve(strict=True)
        metadata=directory.stat()
        if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid!=os.getuid() or metadata.st_mode&0o077:
            raise ValueError("Private socket directory required")
        env.update(PGHOST=str(directory),PGPORT=str(args.port or 5432),PGUSER=args.user,PGDATABASE=args.database)
    else:
        if any(v is not None for v in (args.database,args.user,args.port)):
            parser.error("Select database, user and port in the URL file or with --socket-dir")
        url = urlsplit(args.database_url_file.read_text().strip())
        if (url.scheme not in {"postgres", "postgresql"} or url.hostname not in {"localhost", "127.0.0.1", "::1"}
                or not url.username or not url.path.strip("/") or url.query or url.fragment):
            raise ValueError("An explicit local PostgreSQL database is required")
        env.update(PGHOST=url.hostname, PGPORT=str(url.port or 5432), PGUSER=unquote(url.username),
                   PGPASSWORD=unquote(url.password or ""), PGDATABASE=unquote(url.path[1:]))
    env.update(PGCONNECT_TIMEOUT="5",PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=60000 -c search_path=pg_catalog,public")
    psql = shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
    if merchant_mode or key_mode:
        import runpy
        witness_tool = runpy.run_path(str(Path(__file__).with_name("merchant_witness.py")))
        try:
            if key_mode:
                return witness_tool["run"](psql,env,args.compare_personal_key_witness,witness_tool["KEY_FORMAT"])
            return witness_tool["run"](psql, env, args.compare_merchant_witness)
        except (OSError, ValueError):
            print("Unable to obtain the requested database witness. Check the reference, database and read permissions.", file=sys.stderr)
            return 1
    directory = Path(__file__).resolve().parent / "sql"
    queries = [(directory / "reconcile-wallets.sql").read_text()]
    if check_jobs:
        queries.append((directory / "reconcile-pending-jobs.sql").read_text())
    if args.worker_cutover:
        queries.append((directory / "worker-cutover.sql").read_text())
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
    if check_jobs:
        jobs = json.loads(lines[1])
        mismatch_fields = ("reservation_bucket_mismatches","budget_hold_mismatches", "quote_or_owner_mismatches", "submission_receipt_mismatches",
                           "missing_reservations", "reservation_posting_mismatches", "premature_terminal_postings")
        if set(jobs) != {"observed_pending_jobs", *mismatch_fields} or any(type(n) is not int or n<0 for n in jobs.values()):
            raise ValueError("Unexpected pending Job reconciliation response")
        report["pending_jobs"] = jobs
        mismatched |= any(jobs[k] for k in mismatch_fields)
    if args.worker_cutover:
        worker = json.loads(lines[2])
        fields = {"live_sessions", "offered_attempts", "started_attempts", "unknown_attempts",
                  "unrecognized_attempts", "unconfirmed_closures", "unconfirmed_rejections",
                  "unexpired_input_download_grants"}
        if set(worker) != fields or any(type(value) is not int or value < 0 for value in worker.values()):
            raise ValueError("Unexpected Worker authority report")
        report["worker_cutover"] = worker
        mismatched |= any(worker.values())
    print(json.dumps(report,sort_keys=True))
    return 2 if mismatched else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RuntimeError):
        sys.exit("Unable to complete read-only wallet reconciliation. Check local configuration and table access.")
