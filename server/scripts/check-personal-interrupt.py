#!/usr/bin/env python3.12
"""Run only the personal interrupt and delivery-ordering tests with the pinned 0.5B CPU model."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from local_test_model_memory import weight_slot
from owned_postgres import database

ROOT = Path(__file__).resolve().parents[1]


def main():
    if not __debug__:
        raise RuntimeError("Assertions required")
    cli = argparse.ArgumentParser()
    cli.add_argument("--environment", required=True, type=Path)
    cli.add_argument("--binaries", type=Path)
    args = cli.parse_args()
    private = args.environment.resolve(strict=True)
    runtime = private / "model-runtime"
    model = json.loads((ROOT / "config/local-model.lock.json").read_bytes())["model"]
    if model["sha256"] != "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db":
        raise ValueError("Only the pinned Qwen 0.5B test model is allowed")
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ORANGE_", "STRIPE_"))}
    env.update(ORANGE_PERSONAL_INTERRUPT_TEST="1", ORANGE_PRICED_WORKER_TESTS="1",
               ORANGE_TEST_USER_CONFIG_FILE=str(private / "identity/user-config.json"),
               ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime), CARGO_NET_OFFLINE="true",
               CARGO_BUILD_JOBS="1", CARGO_INCREMENTAL="0")
    if args.binaries:
        env["ORANGE_TEST_ISOLATION_PACKAGE_BIN"] = str(args.binaries.resolve(strict=True))
    with weight_slot(runtime / (model["sha256"] + ".gguf"), model):
        with database(private / "database-url", "orange_provider_interrupt_") as (_, url):
            result = subprocess.run([sys.executable, "-B", "scripts/check-real-worker.py"], cwd=ROOT,
                                    env=dict(env, ORANGE_TEST_DATABASE_URL=url), text=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=1800)
            print(result.stdout, flush=True)
            result.check_returncode()
            assert "test result: ok. 2 passed; 0 failed" in result.stdout
            assert result.stdout.count("PERSONAL_INTERRUPT same_connection_replacement=true old_intent_refused=1 new_task_delivered=1") == 1
            assert result.stdout.count("PERSONAL_INTERRUPT delivery_first=true stale_refused=1 settlements=1 cleanup_releases=0") == 1
            assert result.stdout.count("PERSONAL_INTERRUPT cleanup_pending=true held=true can_resume=false") == 1
            elapsed, = re.findall(r"PERSONAL_INTERRUPT cancellation_first=true cleanup_ms=(\d+) attempts_closed=1 release=1 charge=0 duplicates=0",result.stdout)
            assert 0 <= int(elapsed) <= 10000
    print("PASS two personal interrupt orderings, zero duplicate effects; CPU only, no real payment", flush=True)


if __name__ == "__main__":
    main()
