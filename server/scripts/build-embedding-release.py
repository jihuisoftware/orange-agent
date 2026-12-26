#!/usr/bin/env python3
"""Build the selected CPU release executables from two independent pinned source trees."""
import argparse
from local_distribution_profiles import PROFILES, PLATFORM_PROGRAMS
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("--commit", required=True)
parser.add_argument("--profile", choices=(*PROFILES,"personal","platform","market-report","knowledge","model-manifest"), default="embedding")
args = parser.parse_args()
if args.profile in ("personal","platform"):
    programs = ("orange-user-api","orange-worker-gateway","orange-worker") if args.profile=="personal" else PLATFORM_PROGRAMS
    packages = ["-p","orange-control-plane","-p","orange-worker"]
    if args.profile=="personal":
        programs+=("orange-personal-node","network-coordinator","network-relay")
        packages+=["-p","network-coordinator","-p","network-relay"]
    target_args = [part for name in programs for part in ("--bin",name)]
elif args.profile == "model-manifest":
    programs = ["orange-model-manifest","model-fetch"]
    packages = ["-p","orange-model-runtime"]
    target_args = ["--bin","orange-model-manifest","--bin","model-fetch"]
elif args.profile == "knowledge":
    programs = ["orange-knowledge"]
    packages = ["-p","orange-agent-runtime"]
    target_args = ["--bin","orange-knowledge"]
elif args.profile == "market-report":
    programs = ["orange-market-report"]
    packages = ["-p","orange-control-plane"]
    target_args = ["--bin","orange-market-report"]
else:
    programs = PROFILES[args.profile].programs
    packages = ["-p","orange-model-runtime"]
    target_args = PROFILES[args.profile].cargo_args
if len(args.commit)!=40 or any(c not in "0123456789abcdef" for c in args.commit):
    raise SystemExit("Supply a complete immutable local commit")
if platform.system()!="Darwin" or platform.machine()!="arm64":
    raise SystemExit("Only the macOS arm64 development distribution is qualified here")
dest = root / ".local" / (args.profile + "-release") / args.commit
dest.mkdir(parents=True,exist_ok=True)
target = "aarch64-apple-darwin"
rustup = shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup"
cargo = Path(subprocess.check_output([rustup,"which","--toolchain","1.97.1","cargo"],text=True).strip())
epoch = subprocess.check_output(["git","show","-s","--format=%ct",args.commit],cwd=root,text=True).strip()
report = {"profile":args.profile,"source_commit":args.commit,"target":target,"macos":platform.mac_ver()[0],"rustc":subprocess.check_output([cargo.parent/"rustc","--version"],text=True).strip()}
builds=[]
if args.profile=="personal":
    import fcntl
    import runpy
    import time
    guard=(dest/".compile.lock").open("a")
    fcntl.flock(guard,fcntl.LOCK_EX|fcntl.LOCK_NB)
    if subprocess.check_output(["git","show",args.commit+":./scripts/build-embedding-release.py"],cwd=root)!=Path(__file__).read_bytes():
        raise ValueError("Run the selected commit's personal build recipe")
    helper="apps/desktop/scripts/rust_release_paths.py"
    path_script=root.parent/helper
    if subprocess.check_output(["git","show",args.commit+":"+helper],cwd=root.parent)!=path_script.read_bytes():
        raise ValueError("Use the path mappings from the selected revision")
    paths=runpy.run_path(str(path_script))
    checkpoint=dest/"first-build.json"
    if checkpoint.is_file():
        saved=json.loads(checkpoint.read_bytes())
        if saved["environment"]!=report or set(saved["files"])!=set(programs):
            raise ValueError("Different first build environment")
        for name,value in saved["files"].items():
            prior=(dest/"first"/name).read_bytes()
            paths["reject_private_paths"](prior,root.parent,cargo.parent.parent)
            if hashlib.sha256(prior).hexdigest()!=value:
                raise ValueError("First build no longer matches receipt")
        builds.append(saved["files"])
    if (dest/"native-build.json").is_file():
        existing=json.loads((dest/"native-build.json").read_bytes())
        if (not builds or not existing.get("reproducible") or existing["builds"]!=[builds[0],builds[0]]
            or any(existing.get(k)!=v for k,v in report.items())
            or any(hashlib.sha256((dest/name).read_bytes()).hexdigest()!=builds[0][name] for name in programs)):
            raise ValueError("Existing native receipt conflict")
        print(json.dumps(existing));sys.exit(0)
    if shutil.disk_usage(dest).free<8*1024**3:
        raise SystemExit("Insufficient scratch space for personal build")
with tempfile.TemporaryDirectory(prefix="oe-build-") as tmp:
    tmp=Path(tmp).resolve() if args.profile=="personal" else Path(tmp)
    import runpy
    shared = runpy.run_path(str(root.parent / "scripts/export_shared_workspace.py"))
    if subprocess.check_output(["git", "show", args.commit+":scripts/export_shared_workspace.py"],cwd=root.parent) != (root.parent/"scripts/export_shared_workspace.py").read_bytes():
        raise ValueError("Use the exporter from the pinned release revision")
    for i in range(len(builds),2):
        tree=tmp/str(i)/"source"
        tree.parent.mkdir(parents=True)
        shared["export"](tree, args.commit, "server")
        env=dict(os.environ,PATH=str(cargo.parent)+os.pathsep+os.environ['PATH'],CARGO_INCREMENTAL="0",CARGO_NET_OFFLINE="true",
                 CARGO_TARGET_DIR=str(tree/'target'),CARGO_PROFILE_RELEASE_STRIP="symbols",SOURCE_DATE_EPOCH=epoch,
                 RUSTFLAGS="--remap-path-prefix="+str(tree)+"=/orange-agent",CFLAGS="-ffile-prefix-map="+str(tree)+"=/orange-agent")
        command=[cargo,"build","--locked","--offline","--target",target,"--release",*packages,*target_args]
        if args.profile=="personal":
            paths["bind_sources"](env,cargo,tree,"/orange-agent")
            env["CARGO_BUILD_JOBS"]=str(min(3,max(1,int(os.environ.get("CARGO_BUILD_JOBS","1")))))
            print("Independent personal build",i+1,flush=True)
            with subprocess.Popen(command,cwd=tree,env=env,start_new_session=True) as child:
                try:
                    while child.poll() is None:
                        if shutil.disk_usage(tree).free<4*1024**3:
                            raise RuntimeError("Paused for disk pressure")
                        time.sleep(4)
                    if child.returncode:
                        raise subprocess.CalledProcessError(child.returncode,command)
                finally:
                    if child.poll() is None:
                        import signal
                        os.killpg(child.pid,signal.SIGTERM)
                        try:child.wait(timeout=15)
                        except subprocess.TimeoutExpired:
                            os.killpg(child.pid,signal.SIGKILL)
                            child.wait()
        else:
            subprocess.run(command,cwd=tree,env=env,check=True)
        files={}
        for name in programs:
            artifact=tree/"target"/target/"release"/name
            linkage=subprocess.check_output(["otool","-L",artifact],text=True).splitlines()[1:]
            if any(not line.strip().startswith(("/usr/lib/","/System/Library/")) for line in linkage):
                raise ValueError("unbundled native dependency")
            binary=artifact.read_bytes()
            if args.profile=="personal":
                paths["reject_private_paths"](binary,tree,tmp,root.parent,cargo.parent.parent)
            files[artifact.name]=hashlib.sha256(binary).hexdigest()
            if i==1 and builds[0][artifact.name]==files[artifact.name]:
                shutil.copy2(artifact,dest/artifact.name)
        builds.append(files)
        if i==0:
            if args.profile=="personal":
                (dest/"first").mkdir(exist_ok=True)
                for name in programs:
                    shutil.copy2(tree/"target"/target/"release"/name,dest/"first"/name)
                tmp_receipt=dest/"first-build.pending"
                tmp_receipt.write_text(json.dumps({"environment":report,"files":files},indent=2)+"\n")
                tmp_receipt.replace(checkpoint)
            # Once the first hashes are recorded the private target directory is no longer used.
            shutil.rmtree(tree/"target")
    report.update(builds=builds,reproducible=(builds[0]==builds[1]))
    (dest/"native-build.json").write_text(json.dumps(report,indent=2)+"\n")
    if not report["reproducible"]:
        raise SystemExit("Native binaries differ; see native-build.json")
    print(json.dumps(report))
