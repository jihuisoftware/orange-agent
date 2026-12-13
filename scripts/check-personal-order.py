#!/usr/bin/env python3.12
"""Run only personal text order admission or read-only result checks. Private loopback services and development credits."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlsplit

from local_test_model_memory import weight_slot
from owned_postgres import database

ROOT = Path(__file__).resolve().parents[1]


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment", type=Path, default=ROOT / ".local")
    mode=cli.add_mutually_exclusive_group()
    mode.add_argument("--cancel",action="store_true",help="Exercise reviewed personal cancellations")
    mode.add_argument("--stream",action="store_true",help="Check temporary previews and the commit boundary")
    mode.add_argument("--result",action="store_true",help="Check personal answer access with a committed text fixture")
    args=cli.parse_args()
    private = args.environment.resolve(strict=True)
    runtime = private / "model-runtime"
    model = json.loads((ROOT / "config/local-model.lock.json").read_bytes())["model"]
    if model["repository"] != "Qwen/Qwen2.5-0.5B-Instruct-GGUF":
        raise ValueError("Only the approved 0.5B test pin is allowed")
    config = private / "identity/user-config.json"
    issuer = urlsplit(json.loads(config.read_bytes())["issuer"])
    if issuer.hostname not in ("localhost", "127.0.0.1", "::1"):
        raise ValueError("Local identity required")
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ORANGE_", "STRIPE_"))}
    env.update(CARGO_NET_OFFLINE="true", ORANGE_PERSONAL_ORDER_TEST="stream" if args.stream else "cancel" if args.cancel else "result" if args.result else "1",
               ORANGE_TEST_USER_CONFIG_FILE=str(config), ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime))
    weight = runtime / (model["sha256"] + ".gguf")
    with weight_slot(weight, model), database(private / "database-url", "orange_text_order_") as (_, url):
        env["ORANGE_TEST_DATABASE_URL"] = url
        subprocess.run([sys.executable, "-B", "scripts/check-real-worker.py"], cwd=ROOT, env=env,
                       check=True, timeout=1200)


if __name__ == "__main__":
    main()
