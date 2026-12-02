#!/usr/bin/env python3.12
"""Verify model, region, price ceiling and slot constraints with owned development services."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
from contextlib import nullcontext
from owned_postgres import database
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]

def main():
    cli=argparse.ArgumentParser(description=__doc__);cli.add_argument("--environment",type=Path,default=ROOT/".local")
    installers=cli.add_mutually_exclusive_group()
    installers.add_argument("--installed",action="store_true")
    installers.add_argument("--bin-directory",type=Path)
    args=cli.parse_args();private=args.environment.resolve(strict=True)
    schema=json.loads((ROOT/"contracts/json-schema/pricing.schema.json").read_bytes())
    api=json.loads((ROOT/"contracts/openapi/pricing.v1.json").read_bytes())
    assert json.loads(json.dumps(api["components"]["schemas"]).replace("#/components/schemas/","#/$defs/"))==schema["$defs"]
    assert set(schema["$defs"]["TextPlacement"]["properties"]["region_id"]["enum"])==set(json.loads((ROOT/"config/service-regions.json").read_bytes())["regions"])
    env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
    selected=binaries(None) if args.installed else nullcontext(args.bin_directory)
    with selected as bin_dir,database(private/"database-url","orange_text_placement_") as (_,url):
        if bin_dir:env["ORANGE_PLACEMENT_BIN"]=str(bin_dir.resolve(strict=True))
        env.update(CARGO_NET_OFFLINE="true",ORANGE_TEST_DATABASE_URL=url,ORANGE_TEXT_PLACEMENT_TEST="1",ORANGE_PRICED_WORKER_TESTS="1",
            ORANGE_TEST_MODEL_RUNTIME_ROOT=str(private/"model-runtime"),ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),
            ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"))
        proc=subprocess.run([sys.executable,"scripts/check-real-worker.py"],cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1200)
        print(proc.stdout,flush=True);proc.check_returncode()
        receipts=[json.loads(l.partition("regional_settlement ")[2]) for l in proc.stdout.splitlines() if "regional_settlement {" in l]
        receipt,=receipts
        assert receipt["region"]=="jp" and 0<receipt["charged"]<=receipt["reserved_at_submission"]<=receipt["ceiling"]
        assert receipt["remaining_pins"]==0 and receipt["closed_attempts"]==1
        assert len(set(re.findall(r"^test .*::placement_cases::(\w+) \.\.\. (?:regional_settlement \{[^\n]*\}\n)*ok$",proc.stdout,re.M)))==4
    print("PASS exact regional capacity, cost ceilings and atomic development holds",flush=True)

if __name__=="__main__":main()
