#!/usr/bin/env python3.12
"""Repeat the same owned functional tasks in two independent real 0.5B sessions."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid
from shared_runtime_exports import verified_exports

ROOT=Path(__file__).resolve().parents[1]
def main():
    p=argparse.ArgumentParser();p.add_argument("--model-runtime",type=Path,required=True)
    a=p.parse_args()
    rev=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):raise ValueError("Clean source required")
    base=ROOT/".local/loop-matrix"/rev;base.mkdir(parents=True,exist_ok=True)
    out=base/uuid.uuid4().hex;out.mkdir(mode=0o700)
    from loop_test_corpus import fixed
    corpus=base/"comparison-corpus.json";fixed(corpus)
    corpus_sha=hashlib.sha256(corpus.read_bytes()).hexdigest()
    results=[]
    with tempfile.TemporaryDirectory(dir=base) as scratch:
        arc,digest=verified_exports(ROOT,rev,Path(scratch),base)
        for attempt in (1,2):
            path=out/f"actual-{attempt}.log"
            cmd=[sys.executable,"scripts/check-real-agent.py","--model-protocol","responses","--model-runtime-root",a.model_runtime.resolve(strict=True),
                 "--checkpoint-lineage","--host-protocol","--host-queued-input","--host-tool-view","--host-pause","--loop-matrix","--loop-corpus",corpus,
                 "--checkpoint-archive",arc,"--checkpoint-sha256",digest]
            with path.open("x") as log:
                run=subprocess.run(cmd,cwd=ROOT,stdout=log,stderr=subprocess.STDOUT,env=dict(os.environ,CARGO_NET_OFFLINE="true"),timeout=1800)
            contents=path.read_text();print(contents,flush=True)
            if run.returncode==77:
                skip=json.loads(contents.strip().splitlines()[-1])
                if skip.get("disposition")!="skip_insufficient_model_memory" or skip.get("model_launched") is not False:raise ValueError("Unknown memory refusal")
                print(json.dumps(skip),flush=True);raise SystemExit(77)
            run.check_returncode()
            actual=json.loads(contents.strip().splitlines()[-1])
            assert actual["passed"] and actual["model_stopped"] and actual["reopen_no_replay"] and actual["sentinel_matched"]
            assert actual["model_sha256"]=="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db"
            assert actual["checkpoint_lineage"]["source_archive_sha256"]==digest
            controls=actual["host_protocol"]
            assert controls["queued_input"]["per_step_occurrences"]==[0,1] and controls["step_tool_views"]["offered_counts"]==[4,0]
            assert controls["pause"]["new_model_calls_while_paused"]==0 and controls["approved_operations"]==1
            cases=actual["loop_matrix"];assert cases["no_tool"]["calls"]==1 and cases["two_files"]["operations"]=={"succeeded":2}
            assert cases["repeated_error"]["operations"]=={"failed":2} and cases["cancellation"]["signal_after_durable_dispatch"]
            assert cases["cancellation"]["calls"]==1 and cases["cancellation"]["committed"]==0 and cases["cancellation"]["operations"]=={}
            results.append(dict(test_run=actual["test_run_id"],model=actual["model_sha256"],tasks=cases,log=str(path.relative_to(ROOT))))
    assert len({item["test_run"] for item in results})==2
    print(json.dumps(dict(server=rev,archive=arc.name,archive_sha256=digest,real_repetitions=2,independent_sessions=True,identical_corpus_sha256=corpus_sha,
                         runs=results,scope="Both actual file results must match. Model-proposed call counts per turn are reported as observed.")),flush=True)
if __name__=="__main__":main()
