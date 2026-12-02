#!/usr/bin/env python3.12
"""Run the four underlying permission suites against private development services, then verify every required Rust case."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import sys

ROOT=Path(__file__).resolve().parents[1]


def require_case(log,case):
    pattern=r"^test "+re.escape(case)+r" \.\.\. (?:\{[^\n]*\}\n)*ok$"
    if not re.search(pattern,log,re.M):raise ValueError("Missing passing backend case "+case)


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    args=cli.parse_args()
    folder=args.environment.resolve(strict=True)
    matrix=json.loads((ROOT/"contracts/registry/text-role-walkthrough.v1.json").read_bytes())
    actors=matrix["actors"]
    assert matrix["version"]==1 and set(actors)=={"consumer","provider","member","platform_operator"}
    database=folder/"database-url";identity=folder/"identity"
    commands={
        "TRUSTED-PRICING-001":["check-trusted-pricing.py"],
        "EXECUTION-RECEIVER-001":["check-execution-receiver.py"],
        "PRD-001.03":["check-business-ownership.py","--check","lifecycle","--database-url-file",database,"--identity-config",identity/"user-config.json"],
        "ADMIN-AUDIT-001":["check-admin-audit.py","--database-url-file",database,"--identity-config",identity/"admin-config.json"],
    }
    required={g:set() for g in commands}
    for actor in actors.values():
        assert set(actor)=={"allow","deny"} and actor["allow"]!=actor["deny"]
        for rule in actor.values():required[rule["gate"]].add(rule["case"])
    assert all(required.values())
    env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","STRIPE_"))}
    env.update(CARGO_NET_OFFLINE="true",ORANGE_TEST_DATABASE_URL_FILE=str(database),
               ORANGE_TEST_USER_CONFIG_FILE=str(identity/"user-config.json"),ORANGE_TEST_OIDC_CONFIG_FILE=str(identity/"admin-config.json"),
               ORANGE_TEST_MODEL_RUNTIME_ROOT=str(folder/"model-runtime"))
    model=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
    shared=ROOT/".local"/"role-walkthrough"
    shared.mkdir(mode=0o700,parents=True,exist_ok=True)
    retained=Path(tempfile.mkdtemp(prefix="run-",dir=shared))
    print("Private role evidence: "+str(retained.relative_to(ROOT)),flush=True)
    checks={}
    for gate,command in commands.items():
        proc=subprocess.run([sys.executable,"scripts/"+command[0],*command[1:]],cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=1500)
        path=retained/(gate+".log")
        with open(path,"xb",opener=lambda path,flags:os.open(path,flags,0o600)) as out:
            out.write(proc.stdout)
        if proc.returncode:
            print(proc.stdout.decode(errors="replace")[-5000:],flush=True)
            proc.check_returncode()
        body=proc.stdout.decode()
        for case in required[gate]:require_case(body,case)
        digest=hashlib.sha256(proc.stdout).hexdigest()
        # Retain the actual successful lines as well as the complete subprocess digest.
        for case in sorted(required[gate]):print("verified_case "+case,flush=True)
        checks[gate]=digest
    print(json.dumps({"role_walkthrough":"local_text","actors":actors,"gate_output_sha256":checks,"model_sha256":model["sha256"]}),flush=True)


if __name__=="__main__":main()
