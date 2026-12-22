#!/usr/bin/env python3.12
"""Export the exact runtime twice, compile it as an independent workspace and qualify optional pinned-model recovery."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from checkpoint_runtime_source import unpack_runtime
from shared_runtime_exports import verified_exports

ROOT=Path(__file__).resolve().parents[1]
def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--small-model",action="store_true")
    p.add_argument("--model-runtime-root",type=Path,default=ROOT/".local/model-runtime")
    p.add_argument("--fork",action="store_true",help="Include the actual independent child in the small-model qualification")
    p.add_argument("--scheduled-summary",action="store_true",help="Wait for a real local scheduled summary with the 0.5B model")
    p.add_argument("--host-protocol",action="store_true",help="Verify actual scoped runtime protocol approval and reconnect")
    p.add_argument("--host-queued-input",action="store_true")
    p.add_argument("--host-tool-view",action="store_true")
    p.add_argument("--host-pause",action="store_true")
    args=p.parse_args()
    if args.host_pause and not args.host_protocol:p.error("Pause requires --host-protocol")
    if args.host_tool_view and not args.host_protocol:p.error("Tool view requires --host-protocol")
    if args.host_queued_input and not args.host_protocol:p.error("Queued input requires --host-protocol")
    if args.host_protocol and (not args.small_model or args.fork or args.scheduled_summary):p.error("--host-protocol requires its own small-model run")
    if args.scheduled_summary and not args.small_model:p.error("--scheduled-summary requires --small-model")
    if args.fork and not args.small_model:p.error("--fork requires --small-model")
    rev=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain","--untracked-files=no"],cwd=ROOT):raise ValueError("Committed runtime source required")
    directory=ROOT/".local/checkpoint-releases"/rev;directory.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=directory,prefix="build-") as tmp:
        tmp=Path(tmp)
        archive,digest=verified_exports(ROOT,rev,tmp,directory)
        if args.small_model:
            result=subprocess.run([sys.executable,"scripts/check-real-agent.py","--checkpoint-lineage","--model-protocol","responses","--model-runtime-root",args.model_runtime_root.resolve(strict=True),
                                   *(["--checkpoint-fork"] if args.fork else []),*(["--scheduled-summary"] if args.scheduled_summary else []),*(["--host-protocol"] if args.host_protocol else []),*(["--host-queued-input"] if args.host_queued_input else []),*(["--host-tool-view"] if args.host_tool_view else []),*(["--host-pause"] if args.host_pause else []),"--checkpoint-archive",archive,"--checkpoint-sha256",digest],cwd=ROOT)
            if result.returncode==77:raise SystemExit(77)
            result.check_returncode()
        else:
            extracted=unpack_runtime(archive,digest,tmp/"standalone",ROOT)
            cargo=Path(subprocess.check_output([shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup","which","--toolchain","stable","cargo"],text=True).strip())
            env=dict(os.environ,CARGO_NET_OFFLINE="true",CARGO_TARGET_DIR=str(tmp/"target"),PATH=str(cargo.parent)+os.pathsep+os.environ["PATH"])
            subprocess.run([cargo,"test","--offline","--locked","-p","orange-agent-runtime","--lib","engine::tests::checkpoint"],cwd=extracted,env=env,check=True)
            subprocess.run([cargo,"build","--offline","--locked","-p","orange-agent-runtime","--example","local-agent"],cwd=extracted,env=env,check=True)
        print(json.dumps(dict(runtime_source=rev,archive=archive.name,archive_sha256=digest,identical_sources=2,actual_small_model=args.small_model,fork_verified=args.fork,scheduled_summary_verified=args.scheduled_summary,host_protocol_verified=args.host_protocol,host_queued_input_verified=args.host_queued_input,tool_view_verified=args.host_tool_view,host_pause_verified=args.host_pause)),flush=True)
if __name__=="__main__":main()
