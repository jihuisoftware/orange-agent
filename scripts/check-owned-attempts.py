#!/usr/bin/env python3.12
"""Verify attempt history over real HTTP and mTLS on a disposable PostgreSQL database."""
import argparse
import hashlib
from contextlib import ExitStack
import os
import json
import re
from pathlib import Path
import subprocess
import sys
import tempfile
from acceptance_origins import reserve_origins
from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]
CASE="input_cases::attempt_history::three_real_offers_remain_scoped_after_reconnect_deletion_and_membership_revocation"


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment",type=Path,default=ROOT/".local")
    parser.add_argument("--bin-directory",type=Path,help="Source-built binaries; default uses the verified package for this checkout")
    parser.add_argument("--web-repo",type=Path,help="Exercise the independent built Web client with Chrome")
    parser.add_argument("--static-site",type=Path,help="Verified extracted site for the browser run")
    parser.add_argument("--execution-capacity",action="store_true",help="Require the submitter's actual quota view and loss of access in Chrome")
    args=parser.parse_args()
    if args.execution_capacity and not args.web_repo:parser.error("--execution-capacity requires --web-repo")
    if args.static_site and not args.web_repo:parser.error("--static-site requires --web-repo")
    browser={}
    if args.web_repo:
        web=args.web_repo.resolve(strict=True)
        node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
        driver=web/"apps/web/scripts/real-attempt-history.mjs"
        package_env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ.get("PATH",""))
        if not (web/"apps/web/node_modules/@playwright/test/package.json").is_file():
            subprocess.run([node,node.parent.parent/"lib/node_modules/npm/bin/npm-cli.js","ci","--offline","--no-audit","--no-fund",
                            "--cache",web/".local/npm-cache"],cwd=web/"apps/web",env=package_env,check=True)
        snapshot=json.loads((web/"docs/contracts/snapshot.json").read_bytes())
        for filename in ("artifacts.schema.json","artifacts.openapi.json"):
            entry=snapshot["files"][filename]
            local=(web/"docs/contracts"/filename).read_bytes()
            assert hashlib.sha256(local).hexdigest()==entry["sha256"]
            published=json.loads((ROOT/entry["source"]).read_bytes());client=json.loads(local)
            if filename.endswith("schema.json"):
                for name in (("JobAttemptHistory","JobAttemptSummary","JobExecutionCapacity") if args.execution_capacity else ("JobAttemptHistory","JobAttemptSummary")):
                    assert published["$defs"][name]==client["$defs"][name]
            else:
                operation="/api/v1/owners/{owner}/jobs/{job}/attempts"
                assert published["paths"][operation]==client["paths"][operation]
                if args.execution_capacity:
                    capacity="/api/v1/owners/{owner}/jobs/{job}/execution-capacity"
                    assert published["paths"][capacity]==client["paths"][capacity]
        if not args.static_site:
            subprocess.run([node,web/"scripts/check.mjs"],cwd=web,env=package_env,check=True)
        site=(args.static_site or (web/"apps/web/dist")).resolve(strict=True)
        assert driver.is_file() and (site/"index.html").is_file()
        index_sha=hashlib.sha256((site/"index.html").read_bytes()).hexdigest()
        reserve_origins(43122)
        subprocess.run([sys.executable,web/"scripts/local-tls.py"],cwd=web,check=True)
        browser=dict(ORANGE_ATTEMPT_NODE=str(node),ORANGE_ATTEMPT_BROWSER=str(driver),ORANGE_ATTEMPTS_STATIC_SITE=str(site))
    private=args.environment.resolve(strict=True)
    with ExitStack() as stack:
        bin_dir=stack.enter_context(binaries(args.bin_directory))
        _,url=stack.enter_context(database(private/"database-url","orange_attempt_history_"))
        storage=stack.enter_context(tempfile.TemporaryDirectory())
        identity=private/"identity/user-config.json"
        config=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_USER_BIND="127.0.0.1:0",
                    ORANGE_ARTIFACT_ROOT=storage,ORANGE_USER_CONFIG_FILE=str(identity))
        origin=stack.enter_context(listening(bin_dir/"orange-user-api",config,"User API"))
        env={k:v for k,v in os.environ.items() if not k.startswith("ORANGE_")}
        env.update(**browser,CARGO_NET_OFFLINE="true",ORANGE_OWNED_ATTEMPTS_TEST="1",ORANGE_TEST_DATABASE_URL=url,
                   ORANGE_TEST_USER_CONFIG_FILE=str(identity),ORANGE_TEST_OIDC_CONFIG_FILE=str(private/"identity/admin-config.json"),
                   ORANGE_TEST_ATTEMPT_API=origin)
        result=subprocess.run([sys.executable,"scripts/check-worker-session.py"],cwd=ROOT,env=env,stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT,text=True,timeout=1200)
        print(result.stdout,flush=True);result.check_returncode()
        if browser:
            markers=[json.loads(line[line.index('{"owned_attempt_rows"'):]) for line in result.stdout.splitlines() if '{"owned_attempt_rows"' in line]
            assert markers==[dict(owned_attempt_rows=3,index_sha256=index_sha,visible_retry_times=2,after_reload=3,live_resets=2,personal_empty=True,foreign_job_denied=True,revoked_rows=0,external_origins=0)]
            if args.execution_capacity:
                marker='{"execution_capacity_scope"'
                observed=[json.loads(line[line.index(marker):]) for line in result.stdout.splitlines() if marker in line]
                assert observed==[dict(execution_capacity_scope="original_submitter",blocked_user=True,reopened=True,denied_foreign=True,hidden_after_revocation=True,index_sha256=index_sha)]

        if not re.search(r"^test "+re.escape(CASE)+r" \.\.\. (?:\{[^\n]*\}\n)*ok$",result.stdout,re.M) or "test result: ok. 1 passed; 0 failed" not in result.stdout:
            raise ValueError("Required live history case missing")
    print("PASS ordered real Worker attempts, original submitter, content minimization, deletion and revocation",flush=True)


if __name__=="__main__":main()
