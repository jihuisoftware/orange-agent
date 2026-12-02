#!/usr/bin/env python3.12
"""Verify the actual smoke entry point refuses a too-small budget and the shared file lock serializes children."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from local_test_model_memory import weight_slot

ROOT=Path(__file__).resolve().parents[1]


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--asset-root",type=Path,default=ROOT/".local/model-runtime")
    args=parser.parse_args()
    spec=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
    limit=spec["bytes"]-1
    env=dict(os.environ,ORANGE_TEST_MODEL_RAM_LIMIT_BYTES=str(limit))
    result=subprocess.run([sys.executable,ROOT/"scripts/check-local-model.py","--asset-root",args.asset_root.resolve(),"--both-protocols"],
                          cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=60)
    rows=[json.loads(line) for line in result.stdout.splitlines() if line.startswith("{")]
    assert result.returncode==77 and len(rows)==1,result.stdout[-400:]
    row,=rows
    assert row["disposition"]=="skip_insufficient_model_memory" and row["model_launched"] is False
    assert row["model_sha256"]==spec["sha256"] and row["weight_bytes"]==spec["bytes"] and row["available_bytes"]<=limit
    with tempfile.TemporaryDirectory() as temp:
        path=Path(temp)/"fixture";path.write_bytes(b"x");path.chmod(0o400)
        cmd=[sys.executable,"-c","import fcntl,sys\nf=open(sys.argv[1],'rb')\ntry: fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)\nexcept BlockingIOError:sys.exit(77)",str(path)]
        with weight_slot(path,{"bytes":1,"sha256":""}):
            assert subprocess.run(cmd,check=False).returncode==77
        subprocess.run(cmd,check=True)
        assert path.read_bytes()==b"x"
    print(json.dumps({"model_launches_for_budget_refusal":0,"budget_refusal_exit":77,
                      "weight_file_unchanged":True,"competing_process_serialized":True,"limit_source":row["budget_source"]}))


if __name__=="__main__":main()
