"""Use the same native Cargo selector for Admin fixture preparation and actual execution."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess

CAPACITY_FEATURE="admin-node-capacity-tests"

def worker_tests(cargo,features):
    return [str(cargo),"test","-p","orange-control-plane","--features",features,"--test","worker_sessions","--locked"]

def worker_gateway(cargo):
    return [str(cargo),"build","-p","orange-control-plane","--bin","orange-worker-gateway","--locked"]

def prepare_admin_capacity(root):
    if os.environ.get("CARGO_BUILD_TARGET"):raise ValueError("Use native Worker fixture programs")
    rustup=shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup"
    cargo=Path(subprocess.check_output([rustup,"which","--toolchain","stable","cargo"],text=True).strip())
    env=dict(os.environ,CARGO_NET_OFFLINE="true",PATH=str(cargo.parent)+os.pathsep+os.environ["PATH"])
    artifacts={}
    for name,args in (("worker_sessions",[*worker_tests(cargo,CAPACITY_FEATURE),"--no-run"]),("orange-worker-gateway",worker_gateway(cargo))):
        with subprocess.Popen([*args,"--offline","--message-format=json-render-diagnostics"],cwd=root,env=env,stdout=subprocess.PIPE,text=True) as proc:
            matches=[]
            for line in proc.stdout:
                message=json.loads(line)
                if message.get("reason")=="compiler-artifact" and message.get("executable") and message["target"]["name"]==name:
                    matches.append(Path(message["executable"]))
            if proc.wait():raise RuntimeError("Could not build native fixture "+name)
        (exe,)=matches
        with exe.open("rb") as f:artifacts[name]=hashlib.file_digest(f,"sha256").hexdigest()
    return dict(source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=root,text=True).strip(),
                prepared_before_admin_sessions=True,native_fixture_sha256=artifacts)
