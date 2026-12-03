#!/usr/bin/env python3.12
"""Exercise a persisted budget close request with a real mTLS control connection and an explicit CPU cleanup fixture."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
from owned_postgres import database
from contextlib import ExitStack
from local_test_model_memory import weight_slot
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--small-model",action="store_true",help="Run the fixed 0.5B CPU stop and late retirement with its original charge")
    cli.add_argument("--installed",action="store_true",help="Use the verified platform archive Worker for the real model test")
    args=cli.parse_args()
    if args.installed and not args.small_model:cli.error("--installed requires --small-model")
    private=args.environment.resolve(strict=True)
    with database(private/"database-url","orange_budget_closure_") as (_,url):
        env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
        env.update(ORANGE_BUDGET_CLOSURE_TEST="1",ORANGE_TEST_DATABASE_URL=url,
                   ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),CARGO_NET_OFFLINE="true")
        if args.small_model:
            model=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
            assert model["sha256"]=="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db" and "0.5B" in model["repository"]
            runtime=private/"model-runtime";env.pop("ORANGE_BUDGET_CLOSURE_TEST")
            env.update(ORANGE_CANCEL_REAL_TESTS="1",ORANGE_PRICED_WORKER_TESTS="1",ORANGE_BUDGET_CLOSE_MODEL="1",RUST_TEST_NOCAPTURE="1",ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime))
            with ExitStack() as resources:
                resources.enter_context(weight_slot(runtime/(model["sha256"]+".gguf"),model))
                if args.installed:env["ORANGE_TEST_ISOLATION_PACKAGE_BIN"]=str(resources.enter_context(binaries(None)))
                out=subprocess.run([sys.executable,"scripts/check-real-worker.py"],cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
            print(out.stdout,flush=True);out.check_returncode()
            assert "actual_budget_cancel: supervised_cpu_exit=true original_release=1 charge=0" in out.stdout
            assert "actual_paid_budget_closed: original_posted_charge=" in out.stdout and "2 passed; 0 failed" in out.stdout
            return
        out=subprocess.run([sys.executable,"scripts/check-worker-session.py"],cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
        print(out.stdout,flush=True);out.check_returncode()
        assert "budget_root_closure: retained=100 stop_events_issued_once=true authenticated_cleanup=true released=100" in out.stdout and "1 passed; 0 failed" in out.stdout
if __name__=="__main__":main()
