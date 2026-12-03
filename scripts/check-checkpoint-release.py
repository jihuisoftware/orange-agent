#!/usr/bin/env python3.12
"""Export the exact runtime twice, compile it as an independent workspace and qualify optional pinned-model recovery."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from checkpoint_runtime_source import unpack_runtime

ROOT=Path(__file__).resolve().parents[1]
def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--small-model",action="store_true")
    p.add_argument("--model-runtime-root",type=Path,default=ROOT/".local/model-runtime")
    p.add_argument("--fork",action="store_true",help="Include the actual independent child in the small-model qualification")
    args=p.parse_args()
    if args.fork and not args.small_model:p.error("--fork requires --small-model")
    rev=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain","--untracked-files=no"],cwd=ROOT):raise ValueError("Committed runtime source required")
    directory=ROOT/".local/checkpoint-releases"/rev;directory.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=directory,prefix="build-") as tmp:
        tmp=Path(tmp)
        info=[]
        for n in [1,2]:
            path=tmp/(str(n)+".tar.gz")
            out=subprocess.check_output([sys.executable,"scripts/export-shared-runtime.py","--commit",rev,"--output",path],cwd=ROOT,text=True)
            meta=json.loads(out[out.rindex('\n{')+1:] if '\n{' in out else out)
            with path.open("rb") as f:actual=hashlib.file_digest(f,"sha256").hexdigest()
            assert meta["sha256"]==actual and meta["origin_commit"]==rev;info.append(actual)
        assert info[0]==info[1]
        src=tmp/"1.tar.gz";archive=directory/("orange-shared-runtime-"+info[0][:16]+".tar.gz")
        try:os.link(src,archive)
        except FileExistsError:
            with archive.open("rb") as f:assert hashlib.file_digest(f,"sha256").hexdigest()==info[0]
        if args.small_model:
            result=subprocess.run([sys.executable,"scripts/check-real-agent.py","--checkpoint-lineage","--model-protocol","responses","--model-runtime-root",args.model_runtime_root.resolve(strict=True),
                                   *(["--checkpoint-fork"] if args.fork else []),"--checkpoint-archive",archive,"--checkpoint-sha256",info[0]],cwd=ROOT)
            if result.returncode==77:raise SystemExit(77)
            result.check_returncode()
        else:
            extracted=unpack_runtime(archive,info[0],tmp/"standalone",ROOT)
            cargo=Path(subprocess.check_output([shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup","which","--toolchain","stable","cargo"],text=True).strip())
            env=dict(os.environ,CARGO_NET_OFFLINE="true",CARGO_TARGET_DIR=str(tmp/"target"),PATH=str(cargo.parent)+os.pathsep+os.environ["PATH"])
            subprocess.run([cargo,"test","--offline","--locked","-p","orange-agent-runtime","--lib","engine::tests::checkpoint"],cwd=extracted,env=env,check=True)
            subprocess.run([cargo,"build","--offline","--locked","-p","orange-agent-runtime","--example","local-agent"],cwd=extracted,env=env,check=True)
        print(json.dumps(dict(runtime_source=rev,archive=archive.name,archive_sha256=info[0],identical_sources=2,actual_small_model=args.small_model,fork_verified=args.fork)),flush=True)
if __name__=="__main__":main()
