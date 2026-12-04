#!/usr/bin/env python3.12
"""Exercise a separately built pinned Rig component without linking it to an Orange deliverable."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT=Path(__file__).resolve().parents[1]
PIN="125417d4d6a7891a25f60db537df4818effa4cca"

def main():
    p=argparse.ArgumentParser()
    p.add_argument("--rig-source",type=Path,required=True)
    p.add_argument("--model-runtime",type=Path)
    a=p.parse_args()
    upstream=a.rig_source.resolve(strict=True)
    rev=subprocess.check_output(["git","rev-parse",PIN+"^{commit}"],cwd=upstream,text=True).strip()
    if rev!=PIN:raise ValueError("Missing the reviewed upstream revision")
    current=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    tmp=ROOT/".local/reference-kernels"/current
    tmp.mkdir(parents=True,exist_ok=True)
    cargo=shutil.which("cargo") or "/opt/homebrew/opt/rustup/bin/cargo"
    env=dict(os.environ,CARGO_TARGET_DIR=str(tmp/"rig-target"),CARGO_BUILD_JOBS="2",CARGO_NET_OFFLINE="true",CARGO_INCREMENTAL="0",CARGO_PROFILE_DEV_DEBUG="0")
    with tempfile.TemporaryDirectory(prefix="rig-source-",dir=tmp) as raw:
        source=Path(raw)
        with tempfile.TemporaryFile() as buffer:
            subprocess.run(["git","archive","--format=tar",PIN],cwd=upstream,stdout=buffer,check=True)
            buffer.seek(0)
            with tarfile.open(fileobj=buffer) as archive:archive.extractall(source,filter="data")
        fixture=ROOT/"scripts/fixtures/kernel-references/rig_reference.rs"
        dest=source/"crates/rig-core/src/bin/orange-kernel-reference.rs"
        dest.parent.mkdir(exist_ok=True);assert not dest.exists()
        shutil.copyfile(fixture,dest)
        subprocess.run([cargo,"+1.97.1","build","--offline","--locked","-p","rig-core","--no-default-features","--bin","orange-kernel-reference"],cwd=source,env=env,check=True)
        binary=tmp/"rig-target/debug/orange-kernel-reference"
        digest=hashlib.sha256(binary.read_bytes()).hexdigest()
        sample=dict(id="provider-1",tool="read_file",arguments={"path":"proof.txt"})
        def project(proposal):
            return subprocess.run([binary],input=json.dumps(proposal),capture_output=True,text=True,timeout=5,env={"PATH":os.defpath},cwd=source)
        response=project(sample);response.check_returncode()
        assert json.loads(response.stdout)=={**sample,"paired_result_id":sample["id"]}
        negatives=[{**sample,"id":""},{**sample,"arguments":None},{**sample,"arguments":'{"path":"proof.txt"}'},{**sample,"tool":"unknown"},{**sample,"auto_approve":True}]
        assert all(project(case).returncode!=0 for case in negatives)
        live=None
        if a.model_runtime:
            run=subprocess.run([sys.executable,"scripts/check-real-agent.py","--checkpoint-lineage","--host-protocol","--model-protocol","responses",
                                "--model-runtime-root",a.model_runtime.resolve(strict=True),"--reference-rig-binary",binary,"--reference-rig-sha256",digest],
                               cwd=ROOT,env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
            print(run.stdout,flush=True)
            if run.returncode==77:raise SystemExit(77)
            run.check_returncode()
            live=json.loads(run.stdout.splitlines()[-1])
            assert live["host_protocol"]["rig_provider_call_projected"] and live["model_invocations"]==2 and live["approved_operations"]==1
        print(json.dumps(dict(server=current,reference=PIN,component="rig-core",version="0.46.0",binary_sha256=digest,
                              reference_lock_sha256=hashlib.sha256((source/"Cargo.lock").read_bytes()).hexdigest(),
                              negative_cases=len(negatives),live_host_verified=bool(live),rig_dispatched_tools=0)),flush=True)
if __name__=="__main__":main()
