#!/usr/bin/env python3
"""Build two private Apple Silicon release apps, inspect signatures/ABI, compare and archive."""
from desktop_release_receipts import publish as publish_receipt
from desktop_update_policy import policy as update_policy
import argparse
import fcntl
import gzip
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import runpy
import stat
import shutil
import subprocess
import sys
import tarfile
import tempfile

from environment import APP,ROOT,tool_environment
from bridge_surface import verify_locked_bridge
from model_bundle import STAGED,digest,verify_bundle,verify_embedded
from rust_release_paths import bind_sources, reject_private_paths


def build():
    verify_locked_bridge(ROOT,APP)
    subprocess.run([sys.executable,"-B",ROOT/"scripts/network-source.py"],check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-owned-node.py"],check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-personal-supply-contract.py"], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-personal-order-contract.py"], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-personal-result-contract.py"], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-personal-cancel-contract.py"], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-personal-stream-contract.py"], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-personal-media-contract.py"], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-personal-checkout-contract.py"], check=True)
    subprocess.run([sys.executable, "-B", ROOT / "scripts/verify-wallet-activity-contract.py"], check=True)
    env,tools=tool_environment()
    env.update(FLUTTER_MACOS_ARM64_ONLY="true",CARGO_NET_OFFLINE="true",CARGO_INCREMENTAL="0",ZERO_AR_DATE="1",TZ="UTC")
    bind_sources(env,tools["cargo"],ROOT.parents[1],"/orange-workspace")
    lock=json.loads((ROOT/"config/flutter.lock.json").read_bytes())
    found=json.loads(subprocess.check_output([tools["flutter"],"--suppress-analytics","--version","--machine"],env=env,cwd=ROOT))
    if any(found[field]!=lock[key] for field,key in [("frameworkVersion","version"),("frameworkRevision","framework_revision"),("dartSdkVersion","dart_version")]):
        raise ValueError("Flutter SDK does not match the pinned release")
    verify_bundle(STAGED)
    subprocess.run([sys.executable,ROOT/"scripts/import-runtime.py","--verify"],cwd=ROOT,check=True)
    extra=[]
    engine_pin=ROOT/".local/embedded-codex.sha256"
    if engine_pin.exists():
        expected_pin=engine_pin.read_text().strip()
        if (engine_pin.is_symlink() or not re.fullmatch("[a-f0-9]{64}",expected_pin)
                or env.get("ORANGE_CODEX_BUILD_SHA256")!=expected_pin):
            raise ValueError("Embedded Codex digest does not match build configuration")
        extra.append("--dart-define=ORANGE_CODEX_PREVIEW=true")
    for args in (["pub","get","--enforce-lockfile","--offline"],["build","macos","--release","--no-pub","--target","lib/main.dart",*extra]):
        subprocess.run([tools["flutter"],"--suppress-analytics",*args],cwd=APP,env=env,timeout=1200,check=True)
    product,=(APP/"build/macos/Build/Products/Release").glob("*.app")
    bridge=product/"Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge"
    reject_private_paths(bridge.read_bytes(),ROOT.parents[1],tools["cargo"].parent.parent)


def inspect(app, *, lock_source=None):
    contents=app/"Contents";info=plistlib.loads((contents/"Info.plist").read_bytes())
    exe=contents/"MacOS"/info["CFBundleExecutable"]
    subprocess.run(["codesign","--verify","--deep","--strict",app],check=True)
    ent=plistlib.loads(subprocess.check_output(["codesign","-d","--entitlements",":-",app],stderr=subprocess.DEVNULL))
    expected={"com.apple.security.app-sandbox","com.apple.security.network.client","com.apple.security.files.user-selected.read-write"}
    if any(ent.get(k) is not True for k in expected) or ent.get("com.apple.security.get-task-allow"):
        raise ValueError("Unexpected desktop release entitlements")
    model=verify_embedded(contents)
    marker=json.loads((contents/"Resources/orange-model-embed.json").read_bytes())
    if marker.get("personal_api_origin")!=json.loads((ROOT/"config/personal-account-origin.json").read_bytes())["user_api_origin"]:
        raise ValueError("Desktop login origin was not bound at packaging")
    # During a rollback audit the current checkout may already target a
    # different Worker. Always take the lock from trusted source, not the DMG.
    lock="config/personal-worker.lock.json"
    if lock_source is None:
        raw=(ROOT/lock).read_bytes()
    else:
        if not re.fullmatch(r"[0-9a-f]{40}",lock_source):
            raise ValueError("Full desktop commit required for Worker lock audit")
        # Pre-import receipts point to the original desktop repository root.
        prefix = "apps/desktop/" if subprocess.check_output(
            ["git","ls-tree","--full-tree",lock_source,"--","apps/desktop/config/personal-worker.lock.json"],cwd=ROOT
        ) else ""
        raw=subprocess.check_output(["git","show",f"{lock_source}:{prefix}{lock}"],cwd=ROOT)
    worker_pin=json.loads(raw)
    if marker.get("personal_worker")!=worker_pin:
        raise ValueError("Desktop Worker build pin differs from the selected release")
    if marker["configuration"]!="Release":raise ValueError("Release build required")
    if marker.get("desktop_update")!=update_policy():raise ValueError("Desktop update policy differs from package inputs")
    archs=subprocess.check_output(["xcrun","lipo","-archs",exe],text=True).split()
    if archs!=["arm64"]:raise ValueError("Only the qualified arm64 build may use this package")
    if any(p.is_file() for p in app.rglob("*.gguf")):raise ValueError("Weights are separate from the desktop distribution")
    result=subprocess.run([exe,"--verify-installation"],capture_output=True,text=True,timeout=35,check=True)
    receipt=json.loads(result.stdout)
    dart=(APP/"lib/src/rust/frb_generated.dart").read_text()
    bridge_hash=int(re.search(r"int get rustContentHash => (-?\d+);",dart)[1])
    if receipt!={"bundle_id":info["CFBundleIdentifier"],"bridge_content_hash":bridge_hash}:raise ValueError("Installed bridge ABI mismatch")
    status=json.loads(subprocess.check_output([exe,"--verify-update"],timeout=40))
    if (status.get("state")!="current" or status.get("platform")!="macos-arm64" or status.get("protocol")!="1" or
            status.get("version")!=info["CFBundleShortVersionString"] or status.get("build")!=info["CFBundleVersion"] or
            status.get("runtime")!=model["runtime_commit"] or status.get("worker")!=worker_pin["revision"] or
            status.get("minimumOS")!=info.get("LSMinimumSystemVersion") or status.get("modelOS")!=model["minimum_macos"]):
        raise ValueError("Desktop update probe compatibility mismatch")
    code=subprocess.check_output(["codesign","-dvvv",app],stderr=subprocess.STDOUT,text=True)
    cdhash,=re.findall(r"^CDHash=([0-9a-f]{40})$",code,re.M)
    if status.get("identity")!=cdhash:raise ValueError("Desktop update identity mismatch")
    if update_policy()["feed"] is None:
        if status["channel"]!="unconfigured" or status["signature"]!="local":
            raise ValueError("No publisher registered for this build")
    elif status["channel"]!="configured" or status["signature"]!="publisher":
        raise ValueError("Publisher identity required for an online channel")
    return {"update_probe":status,"worker_pin":worker_pin,"app_bundle_id":info["CFBundleIdentifier"],"version":info["CFBundleShortVersionString"],
            "architectures":archs,"app_minimum_macos":info.get("LSMinimumSystemVersion"),"model_backend_minimum_macos":model["minimum_macos"],
            "runtime_commit":model["runtime_commit"],"sandboxed":True,"bridge_probe":receipt,"local_signature_verified":True}


def archive(app,output):
    index={}
    with output.open("xb") as raw,gzip.GzipFile(fileobj=raw,mode="wb",mtime=0,filename="") as gz,tarfile.open(fileobj=gz,mode="w") as tar:
        for path in [app,*sorted(app.rglob("*"))]:
            relative=path.relative_to(app.parent).as_posix()
            info=tarfile.TarInfo(relative);mode=path.lstat().st_mode
            if stat.S_ISLNK(mode):
                target=os.readlink(path)
                if Path(target).is_absolute() or not path.resolve(strict=True).is_relative_to(app.resolve()):
                    raise ValueError("Uncontained app link "+relative)
                info.type=tarfile.SYMTYPE;info.linkname=target;info.mode=0o777;tar.addfile(info)
                index[relative]=["link",target]
            elif stat.S_ISDIR(mode):
                info.type=tarfile.DIRTYPE;info.mode=0o755;tar.addfile(info);index[relative]=["directory"]
            elif stat.S_ISREG(mode):
                info.mode=0o755 if mode&0o111 else 0o644;info.size=path.stat().st_size
                index[relative]=["file",info.mode,digest(path)]
                with path.open("rb") as stream:tar.addfile(info,stream)
            else:raise ValueError("Unexpected bundle member")
    return index


def package():
    commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    epoch=subprocess.check_output(["git","show","-s","--format=%ct",commit],cwd=ROOT,text=True).strip()
    distribution=ROOT/".local/desktop-distributions";distribution.mkdir(mode=0o700,parents=True,exist_ok=True)
    checkpoint=distribution/"first-build"/commit
    checkpoint.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    with (checkpoint.parent/(commit+".lock")).open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX)
        package_locked(commit,epoch,distribution,checkpoint)


def package_locked(commit,epoch,distribution,checkpoint):
    with tempfile.TemporaryDirectory(prefix="orange-desktop-release-",dir="/private/tmp") as tmp:
        scratch=Path(tmp)
        seen=[];archives=[];probes=[]
        for i in range(2):
            stage=scratch/str(i);tree=stage/"apps/desktop"
            if i==0 and checkpoint.exists():
                record=json.loads((checkpoint/"receipt.json").read_bytes())
                cached=checkpoint/"first.tar.gz"
                if record["source"]!=commit or digest(cached)!=record["sha256"]:
                    raise ValueError("Interrupted desktop checkpoint changed")
                release=tree/"apps/desktop/build/macos/Build/Products/Release"
                release.mkdir(parents=True)
                with tarfile.open(cached) as bundle:bundle.extractall(release,filter="data")
                app,=release.glob("*.app")
                probes.append(inspect(app))
                target=scratch/"0.tar.gz"
                seen.append(archive(app,target));archives.append(target)
                if digest(target)!=record["sha256"] or probes[0]!=record["verification"]:
                    raise ValueError("First desktop build no longer matches its installation probe")
                continue
            shared=runpy.run_path(str(ROOT.parents[1]/"scripts/export_shared_workspace.py"))
            shared["export"](stage,commit,"desktop")
            (tree/".local").mkdir(mode=0o700)
            for name in ("toolchains","pub-cache","model-bundle"):
                subprocess.run(["cp","-cR",(ROOT/".local"/name).resolve(strict=True),tree/".local"/name],check=True)
            env=dict(os.environ,SOURCE_DATE_EPOCH=epoch)
            subprocess.run([sys.executable,tree/"scripts/package-desktop-release.py","--build-checkout"],cwd=tree,env=env,check=True)
            app,=list((tree/"apps/desktop/build/macos/Build/Products/Release").glob("*.app"))
            probes.append(inspect(app))
            target=scratch/(str(i)+".tar.gz");seen.append(archive(app,target));archives.append(target)
            if i==0:
                # Keep the qualified archive across pauses; the second source tree is always built independently.
                with tempfile.TemporaryDirectory(dir=checkpoint.parent) as staging:
                    ready=Path(staging)/"ready";ready.mkdir(mode=0o700)
                    shutil.copyfile(target,ready/"first.tar.gz")
                    checksum=digest(target)
                    if digest(ready/"first.tar.gz")!=checksum:raise ValueError("First archive changed during copy")
                    (ready/"receipt.json").write_text(json.dumps(dict(source=commit,sha256=checksum,verification=probes[0])))
                    ready.rename(checkpoint)
                # Only the app itself is used by the later differing-member diagnostics.
                relative=app.relative_to(tree)
                held=scratch/"first-built.app";app.rename(held)
                shutil.rmtree(tree)
                app=tree/relative;app.parent.mkdir(parents=True)
                held.rename(app)
        hashes=[digest(x) for x in archives]
        if hashes[0]!=hashes[1]:
            differences=[{"member":n,"first":seen[0].get(n),"second":seen[1].get(n)}
                         for n in sorted(set(seen[0])|set(seen[1])) if seen[0].get(n)!=seen[1].get(n)]
            # Retain only differing native executables for diagnosing the signed inputs.
            # The original app artifacts, user data and signing state are never modified.
            diagnostics=distribution/"diagnostics"/commit
            for difference in differences:
                member=difference["member"]
                if member.endswith(("/orange_desktop_bridge","/MacOS/orange_desktop")):
                    for i in range(2):
                        app_root=scratch/str(i)/"apps/desktop/build/macos/Build/Products/Release"
                        dest=diagnostics/str(i)/Path(member).name
                        dest.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
                        shutil.copy2(app_root/member,dest)
            failure={"source":commit,"archive_digests":hashes,"changed_members":differences,"inspections":probes}
            (distribution/(commit+"-differences.json")).write_text(json.dumps(failure,indent=2)+"\n")
            raise ValueError("Independent builds differ; inspect the per-member diagnostics")
        extracted=scratch/"unpacked";extracted.mkdir(mode=0o700)
        with tarfile.open(archives[0]) as tar:tar.extractall(extracted,filter="data")
        app,=list(extracted.glob("*.app"));proof=inspect(app)
        if probes!=[proof,proof]:raise ValueError("Unpacked install probe differs")
        out=distribution/("orange-desktop-macos-arm64-"+hashes[0][:16]+".tar.gz")
        if out.exists():
            if digest(out)!=hashes[0]:raise ValueError("Archive conflict")
        else:
            # The scratch path can be on a different APFS volume.
            with tempfile.NamedTemporaryFile(dir=distribution,delete=False) as tmp_out:
                stage=Path(tmp_out.name)
                try:
                    with archives[0].open("rb") as stream:shutil.copyfileobj(stream,tmp_out)
                    tmp_out.flush();os.fsync(tmp_out.fileno())
                    if digest(stage)!=hashes[0]:raise ValueError("Package copy changed")
                    os.link(stage,out)
                finally:stage.unlink(missing_ok=True)
        report={"source":commit,"archive":out.name,"sha256":hashes[0],"bytes":out.stat().st_size,"clean_builds":2,
                "members":len(seen[0]),"verification":proof,"public_signing_or_notarization":False}
        publish_receipt(distribution,report)
        shutil.rmtree(checkpoint)
        print(json.dumps(report))


if __name__=="__main__":
    parser=argparse.ArgumentParser();parser.add_argument("--build-checkout",action="store_true");args=parser.parse_args()
    if (platform.system(),platform.machine())!=("Darwin","arm64") or sys.version_info[:2]!=(3,12):raise SystemExit("macOS arm64 and Python 3.12 required")
    if args.build_checkout:build()
    else:package()
