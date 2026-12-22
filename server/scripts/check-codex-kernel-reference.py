#!/usr/bin/env python3.12
"""Use a verified published Codex sidecar inside a local no-network, read-only OCI environment."""
import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import uuid
from linux_platform_inputs import local_image_id
from codex_reference_peer import container_args
import sys

ROOT=Path(__file__).resolve().parents[1]
SRI="sha512-OBxW5N8u2/HvI7NPfcZbT7xivaOZhaM53CYtbzsK/V4iSAKd9YndG72gZNuP9hUFm9bDyj5Zk+uUALxaV/NB7g=="
def main():
    p=argparse.ArgumentParser()
    p.add_argument("--archive",required=True,type=Path)
    p.add_argument("--context",default="colima-orange-agent")
    p.add_argument("--profile",choices=["read-only","single-tool"],default="read-only")
    p.add_argument("--live-model-runtime",type=Path,help="Forward only committed Orange model and tool receipts to the reference sidecar")
    a=p.parse_args()
    source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):raise ValueError("Uncommitted comparison")
    with a.archive.open("rb") as f:
        if "sha512-"+base64.b64encode(hashlib.file_digest(f,"sha512").digest()).decode()!=SRI:raise ValueError("Package differs from official versioned SRI")
    docker=["docker","--context",a.context]
    lock=json.loads((ROOT/"config/linux-platform-arm64.lock.json").read_bytes())
    image=local_image_id(docker,lock["build_image"])
    private=ROOT/".local/codex-kernel-reference";private.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=private) as tmp,tarfile.open(a.archive) as archive:
        package=json.load(archive.extractfile("package/package.json"))
        if package["version"]!="0.173.0-linux-arm64":raise ValueError("Unexpected platform package")
        directory="package/vendor/aarch64-unknown-linux-musl/"
        release=Path(tmp)/"dist";release.mkdir()
        for member in archive.getmembers():
            if not member.name.startswith(directory):continue
            relative=Path(member.name.removeprefix(directory))
            if not member.isfile() or relative.is_absolute() or ".." in relative.parts:
                raise ValueError("Unexpected member in the fixed distribution")
            file=release/relative;file.parent.mkdir(parents=True,exist_ok=True)
            with archive.extractfile(member) as src,file.open("xb") as dest:shutil.copyfileobj(src,dest)
            os.chmod(file,0o555 if member.mode & 0o111 else 0o444)
        binary=release/"bin/codex"
        with binary.open("rb") as f:digest=hashlib.file_digest(f,"sha256").hexdigest()
        entry=ROOT/"scripts/fixtures/kernel-references/codex_catalogue.py"
        volume="orange-reference-"+uuid.uuid4().hex
        created=subprocess.check_output([*docker,"volume","create","--label","orange.reference="+volume,volume],text=True).strip()
        if created!=volume:raise ValueError("Could not identify the created volume")
        try:
            seed=[*docker,"run","--rm","--pull=never","--platform","linux/arm64","--network","none","--read-only",
                  "--security-opt","no-new-privileges","--cap-drop","ALL","--pids-limit","32",
                  "--mount","type=volume,source="+volume+",target=/stage","-i","--entrypoint","tar",image,
                  "--extract","--no-same-owner","--directory","/stage","--file","-"]
            with subprocess.Popen(seed,stdin=subprocess.PIPE) as staging:
                try:
                    with tarfile.open(fileobj=staging.stdin,mode="w|") as tar:
                        tar.add(release,arcname="dist");tar.add(entry,arcname="reference.py")
                    staging.stdin.close()
                    if staging.wait(timeout=90):raise ValueError("Failed to seed the owned volume")
                finally:
                    if staging.poll() is None:staging.kill();staging.wait()
            if a.live_model_runtime:
                args=[sys.executable,"scripts/check-real-agent.py","--model-runtime-root",a.live_model_runtime.resolve(strict=True),
                      "--model-protocol","responses","--checkpoint-lineage","--host-protocol","--reference-codex-volume",volume,
                      "--reference-docker-context",a.context]
            else:
                args=container_args(docker,image,volume,a.profile)
            run=subprocess.run(args,cwd=ROOT,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1800 if a.live_model_runtime else 180)
            print(run.stdout,flush=True)
            if run.returncode==77:raise SystemExit(77)
            run.check_returncode()
        finally:
            subprocess.run([*docker,"volume","rm",volume],stdout=subprocess.DEVNULL,check=True)
        observed=json.loads(run.stdout.splitlines()[-1])
        if a.live_model_runtime:
            assert observed["host_protocol"]["codex_sidecar"]["final_text_matched"] and observed["approved_operations"]==1 and observed["model_invocations"]==2 and observed["model_stopped"]
        else:assert observed["denied_before_model"] and observed["executed_tools"]==0
        print(json.dumps(dict(server=source,profile="live-orange" if a.live_model_runtime else a.profile,version=package["version"],artifact_sri=SRI,reference_exe_sha256=digest,oci_image=image,network="none",
                              credential_mounts=0,workspace_mounts=0,observed=observed)),flush=True)
if __name__=="__main__":main()
