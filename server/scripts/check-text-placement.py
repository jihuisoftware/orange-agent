#!/usr/bin/env python3.12
"""Check capacity selection, a bounded quote, and settlement with authenticated local development services."""
import argparse
from contextlib import nullcontext
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

from local_test_model_memory import weight_slot
from owned_postgres import database
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]


def run(command,env,timeout=1500):
    proc=subprocess.run(command,cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=timeout)
    print(proc.stdout,flush=True)
    proc.check_returncode()
    return proc.stdout


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    select=cli.add_mutually_exclusive_group()
    select.add_argument("--installed",action="store_true",help="Use the verified macOS distribution from the current source revision")
    select.add_argument("--bin-directory",type=Path)
    cli.add_argument("--web-repo",type=Path,help="Also verify personal and team purchase flows through actual Chrome")
    cli.add_argument("--static-site",type=Path,help="Verified extracted Web site")
    args=cli.parse_args()
    if args.static_site and not args.web_repo:cli.error("--static-site requires --web-repo")
    private=args.environment.resolve(strict=True)
    schema=json.loads((ROOT/"contracts/json-schema/pricing.schema.json").read_bytes())
    api=json.loads((ROOT/"contracts/openapi/pricing.v1.json").read_bytes())
    assert json.loads(json.dumps(api["components"]["schemas"]).replace("#/components/schemas/","#/$defs/"))==schema["$defs"]
    assert set(schema["$defs"]["TextPlacement"]["properties"]["region_id"]["enum"])==set(json.loads((ROOT/"config/service-regions.json").read_bytes())["regions"])
    runtime=private/"model-runtime"
    model=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
    weight=runtime/(model["sha256"]+".gguf")
    with weight.open("rb") as stream:
        if weight.stat().st_size!=model["bytes"] or hashlib.file_digest(stream,"sha256").hexdigest()!=model["sha256"]:
            raise ValueError("Verified pinned CPU weight required")
    env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
    env.update(CARGO_NET_OFFLINE="true",ORANGE_TEST_DATABASE_URL_FILE=str(private/"database-url"),ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime),
               ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"))
    selected=binaries(None) if args.installed else nullcontext(args.bin_directory)
    with weight_slot(weight,model),selected as programs:
        native=dict(env,ORANGE_TEXT_PLACEMENT_TEST="1",ORANGE_PRICED_WORKER_TESTS="1")
        if programs:native["ORANGE_PLACEMENT_BIN"]=str(programs.resolve(strict=True))
        with database(private/"database-url","orange_text_placement_") as (_,url):
            evidence=run([sys.executable,"scripts/check-real-worker.py"],dict(native,ORANGE_TEST_DATABASE_URL=url))
        assert "placement_receipt: same_original_after_retag_and_second_login=true revoked_session_denied=true" in evidence
        receipt,=[json.loads(l.partition("regional_settlement ")[2]) for l in evidence.splitlines() if "regional_settlement {" in l]
        assert receipt["region"]=="jp" and 0<receipt["charged"]<=receipt["reserved_at_submission"]<=receipt["ceiling"]
        assert receipt["remaining_pins"]==0 and receipt["closed_attempts"]==1
        assert len(set(re.findall(r"^test .*::placement_cases::(\w+) \.\.\. (?:(?:regional_settlement \{[^\n]*\}|placement_receipt: same_original_after_retag_and_second_login=true revoked_session_denied=true)\n)*ok$",evidence,re.M)))==4
        if args.web_repo:
            web=args.web_repo.resolve(strict=True);app=web/"apps/web"
            for filename,key in (("pricing.schema.json","$defs"),("pricing.openapi.json","paths")):
                copy=json.loads((web/"docs/contracts"/filename).read_bytes())[key]
                published=(schema if key=="$defs" else api)[key]
                required=("TextCapacityQuery","TextCapacityView","TextPlacement","ConstrainedTextQuote","JobPlacementReceipt") if key=="$defs" else (
                    "/api/v1/text-capacity","/api/v1/owners/{owner}/constrained-text-quotes","/api/v1/owners/{owner}/jobs/{job}/placement")
                assert all(copy[name]==published[name] for name in required)
            node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
            assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
            env["PATH"]=str(node.parent)+os.pathsep+env["PATH"]
            if not (app/"node_modules/@playwright/test/package.json").is_file():
                subprocess.run([node,node.parent.parent/"lib/node_modules/npm/bin/npm-cli.js","ci","--offline","--no-audit","--no-fund",
                                "--cache",web/".local/npm-cache"],cwd=app,env=env,check=True)
            if not (app/"dist/index.html").is_file():
                subprocess.run([node,web/"scripts/check.mjs"],cwd=web,env=env,check=True)
            code=[sys.executable,"scripts/check-web-compute.py","--bound-placement","--privacy-capture","--web-repo",web,
                  "--node",node,"--database-url-file",private/"database-url"]
            if programs:code+=["--installed-platform-bin",programs.resolve(strict=True)]
            env["ORANGE_WEB_COMPUTE_QA_PORT"]="43128"
            site=(args.static_site or app/"dist").resolve(strict=True)
            env["ORANGE_WEB_COMPUTE_STATIC_SITE"]=str(site)
            for scope in ("personal","team"):
                result=run(code+(["--team-text"] if scope=="team" else []),env)
                data,=[json.loads(l)["verified_browser_placement"] for l in result.splitlines() if l.startswith('{"verified_browser_placement"')]
                assert data["cap"]==1000 and data["region"]=="jp" and data["browser_recovered_original"] and data["fresh_client_receipt"]
                assert 0<data["actual_charge"]<=data["quoted_max"]<=1000 and data["pins_after_cleanup"]==0
                directory,=re.findall(r"^Private generated-test evidence: (\.local/web-compute-[a-zA-Z0-9_-]+)$",result,re.M)
                privacy=json.loads((ROOT/directory/"privacy-boundaries.json").read_bytes())
                assert privacy["browser"]["installedIndexSha256"]==hashlib.sha256((site/"index.html").read_bytes()).hexdigest()
                print(json.dumps({"placement_scope":scope,"result":data,"index_sha256":privacy["browser"]["installedIndexSha256"]}),flush=True)
    print("PASS exact regional capacity, cost ceilings and atomic development holds",flush=True)


if __name__=="__main__":main()
