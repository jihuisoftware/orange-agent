#!/usr/bin/env python3.12
"""Run the small-model team checkout through a real quota refusal, original request approval and settlement."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from local_test_model_memory import weight_slot
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
def main():
    cli=argparse.ArgumentParser(description=__doc__);cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path);cli.add_argument("--web-repo",type=Path,required=True);cli.add_argument("--static-site",type=Path)
    a=cli.parse_args();private=a.environment.resolve(strict=True);web=a.web_repo.resolve(strict=True)
    runtime=private/"model-runtime";model=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"];weight=runtime/(model["sha256"]+".gguf")
    node=Path.home()/".nvm/versions/node/v22.23.2/bin/node";assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
    with weight.open("rb") as f:assert weight.stat().st_size==model["bytes"] and hashlib.file_digest(f,"sha256").hexdigest()==model["sha256"]
    env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
    env.update(PATH=str(node.parent)+os.pathsep+env.get("PATH",""),ORANGE_TEST_DATABASE_URL_FILE=str(private/"database-url"),ORANGE_TEST_MODEL_RUNTIME_ROOT=str(runtime),
               ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"),ORANGE_WEB_COMPUTE_QA_PORT="43128")
    for local,source,route in [("artifacts.openapi.json","artifacts.v1.json","/api/v1/owners/{owner}/jobs"),("cloud-agent.openapi.json","cloud-agent.v1.json","/api/v1/agent/runs/{id}/model/submit")]:
        assert json.loads((web/"docs/contracts"/local).read_bytes())["paths"][route]["post"]["responses"]["429"]==json.loads((ROOT/"contracts/openapi"/source).read_bytes())["paths"][route]["post"]["responses"]["429"]
    app=web/"apps/web"
    if not (app/"node_modules/@playwright/test/package.json").is_file():
        subprocess.run([node,node.parent.parent/"lib/node_modules/npm/bin/npm-cli.js","ci","--offline","--no-audit","--no-fund",
                        "--cache",web/".local/npm-cache"],cwd=app,env=env,check=True)
    if not (app/"dist/index.html").is_file():
        subprocess.run([node,web/"scripts/check.mjs"],cwd=web,env=env,check=True)
    site=(a.static_site or app/"dist").resolve(strict=True)
    env["ORANGE_WEB_COMPUTE_STATIC_SITE"]=str(site)
    with weight_slot(weight,model),binaries(a.bin_directory) as current:
        cmd=[sys.executable,"scripts/check-web-compute.py","--web-repo",web,"--node",node,"--database-url-file",private/"database-url",
             "--installed-platform-bin",current,"--team-text","--admission-backoff","--privacy-capture"]
        run=subprocess.run(cmd,cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1600)
        print(run.stdout,flush=True);run.check_returncode()
        receipts=[json.loads(l) for l in run.stdout.splitlines() if l.startswith('{"charged_microcredits"')]
        assert len(receipts)==1 and int(receipts[0]["charged_microcredits"])>0
        assert "PASS verified browser and service privacy counters" in run.stdout
        # The Rust test independently inspects the browser marker and checks the ledger before releasing capacity.
        rel,=[l.partition(": ")[2] for l in run.stdout.splitlines() if l.startswith("Private generated-test evidence: ")]
        folder=(ROOT/rel).resolve(strict=True);assert folder.parent==ROOT/".local"
        receipt=json.loads((folder/"browser-result.json").read_bytes());assert receipt["admission_key_reused"] is True
        index=hashlib.sha256((site/"index.html").read_bytes()).hexdigest()
        assert receipt["privacy_capture"]["installedIndexSha256"]==index
        print(json.dumps(dict(admission_index=index,refused_holds=0,same_request=True,explicit_reapproval=True,charged=int(receipts[0]["charged_microcredits"]))),flush=True)

if __name__=="__main__":main()
