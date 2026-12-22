#!/usr/bin/env python3.12
"""Two reciprocal CPU text orders, including team budget, source removal, purchase and approved refund."""
import argparse
from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess
from local_test_model_memory import weight_slot
import sys
from owned_postgres import database

ROOT=Path(__file__).resolve().parents[1]


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment",type=Path,default=ROOT/".local")
    parser.add_argument("--income-desktop",type=Path,help="Verify the Flutter income panel against the same settled Jobs")
    parser.add_argument("--income-bridge",type=Path)
    parser.add_argument("--income-sdks",type=Path,help="Test three installed SDK drivers with these settled Jobs")
    parser.add_argument("--user-api",type=Path)
    parser.add_argument("--personal-only",action="store_true",help="Verify two personal wallets without merchant or team setup")
    parser.add_argument("--supply-admission",action="store_true",help="Verify pause and resume through the personal User API with a live CPU Worker")
    args=parser.parse_args()
    if args.supply_admission and not args.personal_only:
        parser.error("Supply checks require personal-only mode")
    if bool(args.income_desktop)!=bool(args.income_bridge) or bool(args.user_api)!=bool(args.income_desktop or args.income_sdks):
        parser.error("Select the User API with an SDK driver configuration or a desktop checkout and bridge")
    private=args.environment.resolve(strict=True)
    env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
    env.update(ORANGE_TEXT_JOURNEY_TEST="1",ORANGE_PRICED_WORKER_TESTS="1",CARGO_NET_OFFLINE="true",
               ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"),
               ORANGE_TEST_MODEL_RUNTIME_ROOT=str(private/"model-runtime"))
    if args.personal_only:
        env["ORANGE_PERSONAL_COMPUTE_TEST"]="1"
        if args.supply_admission:
            env["ORANGE_PERSONAL_SUPPLY_TEST"]="1"
        env.pop("ORANGE_TEST_OIDC_CONFIG_FILE",None)
        if args.user_api:
            binary=args.user_api.resolve(strict=True)
            if binary.name!="orange-user-api":parser.error("Expected the extracted personal User API")
            env["ORANGE_TEST_ISOLATION_PACKAGE_BIN"]=str(binary.parent)
    with ExitStack() as resources:
        model=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
        if model["sha256"]!="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db":
            raise ValueError("Only the approved 0.5B text fixture may run")
        with weight_slot(private/"model-runtime"/(model["sha256"]+".gguf"),model):
            _,url=resources.enter_context(database(private/"database-url","orange_text_journeys_"))
            result=subprocess.run([sys.executable,"scripts/check-real-worker.py"],cwd=ROOT,env=dict(env,ORANGE_TEST_DATABASE_URL=url),
                                  stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1500)
        print(result.stdout,flush=True)
        result.check_returncode()
        if args.personal_only:
            assert "transcription_input::personal_accounts_trade_compute_in_both_directions" in result.stdout
            assert "test result: ok. 1 passed; 0 failed" in result.stdout
            record,=[json.loads(line.partition("personal_compute_receipt ")[2]) for line in result.stdout.splitlines() if "personal_compute_receipt {" in line]
            assert record["settlements"]==record["foreign_cursors_denied"]==record["original_inputs_deleted"]==record["derivative_reads_denied"]==2
            assert len(record["charges"])==len(record["pending_income"])==2 and min(record["charges"]+record["pending_income"])>0
            if args.supply_admission:
                assert result.stdout.count("PERSONAL_SUPPLY paused_attempts=0 paused_charges=0 fresh_heartbeat=1 closed=1 settlements=1 revoked=1")==2
            assert record["remaining_holds"]==0
            assert result.stdout.count("PERSONAL_JOB_RESTORED reads=2 denied_revoked=2 denied_foreign=2 jobs=1 settlements=1")==2
        else:
            assert "two_text_orders_bind_same_people_to_six_product_journeys" in result.stdout and "test result: ok. 1 passed; 0 failed" in result.stdout
            rows=[json.loads(line.partition("text_journey_receipt ")[2]) for line in result.stdout.splitlines() if "text_journey_receipt {" in line]
            record,=rows
            assert record["settled_reciprocal_orders"]==record["sources_deleted"]==record["derivative_reads_denied"]==2
            assert record["original_refund_completed"] and record["member_personal_balance"]==0 and record["refund_microcredits"]=="2000" and record["team_reserved"]=="0"
            assert min(record["team_charge"],record["personal_charge"],record["team_provider_pending"],record["personal_provider_pending"])>0
            assert record["scoped_provider_receipts"]==record["foreign_income_cursors_refused"]==2
        if args.income_sdks:
            from sdk_provider_income import verify
            commands=json.loads(args.income_sdks.read_bytes())["current"]
            print(json.dumps(dict(settled_sdk_earnings=verify(commands,args.user_api.resolve(strict=True),private/"identity/user-config.json",url))),flush=True)
        if args.income_desktop:
            import tempfile
            with tempfile.TemporaryDirectory() as scratch:
                db=Path(scratch)/"database-url";db.touch(mode=0o600);db.write_text(url)
                desktop=args.income_desktop.resolve(strict=True)
                subprocess.run([sys.executable,desktop/"scripts/check-provider-income-live.py","--database-url-file",db,
                    "--server-repo",ROOT,"--environment",private,"--bridge",args.income_bridge.resolve(strict=True),
                    "--server-binary",args.user_api.resolve(strict=True)],cwd=desktop,check=True)
    if args.personal_only:
        print("PASS two independent personal budgets and reciprocal 0.5B settlements on development credits")
        return
    print("PASS same-account six product journeys on pinned 0.5B CPU text; scoped merchant fixture and development credits",flush=True)


if __name__=="__main__":main()
