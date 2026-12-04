#!/usr/bin/env python3.12
"""Compile and exercise the Linux-only reservation verification path in the pinned unprivileged, offline container."""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
import tempfile
import uuid
from linux_platform_inputs import local_image_id

ROOT=Path(__file__).resolve().parents[1]
def main():
    p=argparse.ArgumentParser();p.add_argument("--cache",type=Path,default=ROOT/".local/linux");p.add_argument("--context",default="colima-orange-agent")
    args=p.parse_args();cache=args.cache.resolve(strict=True);api=runpy.run_path(str(ROOT/"scripts/build-linux-platform.py"))
    rev=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    assert not subprocess.check_output(["git","status","--porcelain"],cwd=ROOT)
    lock=json.loads(api["git"]("show",rev+":"+api["LOCK"]))
    docker=["docker","--context",args.context];image=local_image_id(docker,lock["build_image"])
    if not image:raise ValueError("Pinned Linux build image unavailable")
    nonce=uuid.uuid4().hex;name="orange-gpu-broker-check-"+nonce
    script=api["BUILD_SETUP"]+"""
export CARGO_PROFILE_DEV_DEBUG=0
cargo test --offline --locked -p orange-worker --lib broker::groups
cargo test --offline --locked -p orange-worker --lib group_acceptance::tests
cargo build --offline --locked -p orange-worker --bin orange-worker
python3 scripts/check-gpu-group-broker.py --binary "$CARGO_TARGET_DIR/debug/orange-worker"
"""
    with tempfile.TemporaryDirectory(prefix="gpu-broker-linux-",dir=cache) as tmp:
        archive=Path(tmp)/"inputs.tgz";api["context_archive"](rev,lock,cache,archive)
        cmd=[*docker,"run","--rm","--pull=never","--platform","linux/arm64","--name",name,"--label","orange.owned="+nonce,
            "--network","none","--cap-drop","ALL","--security-opt","no-new-privileges","--pids-limit","512",
            "--cpus","1.25","--memory","2600m","--user","65532:65532","--entrypoint","/bin/bash","-e","CARGO_BUILD_JOBS=1",
            "-e","RUSTUP_TOOLCHAIN="+lock["rust_version"],"-e","ORANGE_BUILD_RUST="+lock["rust_version"],"-i",image,"-c",script]
        try:
            with archive.open("rb") as payload:result=subprocess.run(cmd,stdin=payload,stdout=subprocess.PIPE,text=True,timeout=4000)
            print(result.stdout,flush=True);result.check_returncode()
        finally:
            owner=subprocess.run([*docker,"inspect","--format",'{{index .Config.Labels "orange.owned"}}',name],capture_output=True,text=True)
            if owner.returncode==0 and owner.stdout.strip()==nonce:subprocess.run([*docker,"rm","-f",name],check=True)
    report=json.loads(result.stdout.splitlines()[-1])
    assert "fixed_linux_driver_queries_require_health_on_both_sides_of_an_empty_process_read ... ok" in result.stdout and not report["hardware_group_certified"]
    assert report["actual_driver"]=="driver_tool_unavailable" and report["models_launched"]==0
    print(json.dumps(dict(source=rev,platform="linux/arm64",image=image,network="none",linux_adapter_compiled=True,probe_fixture_verified=True,actual=report)),flush=True)
if __name__=="__main__":main()
