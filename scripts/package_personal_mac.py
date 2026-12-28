#!/usr/bin/env python3.12
"""Private development DMG: one sandboxed app plus a separately authorized project runner."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import runpy
import shutil
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
DESK = ROOT/"apps/desktop"
WORK = ROOT/"server/.local/g5j"
OUT = ROOT/".local/releases"
sys.path.insert(0,str(ROOT/"scripts"))
sys.path.insert(0,str(DESK/"scripts"))
from personal_version import desktop_version
from model_bundle import binary_info, check_signature, verify_bundle, STAGED
from rust_release_paths import bind_sources, reject_private_paths
from export_shared_workspace import export
from engine import digest, require, output, atomic, check_private_paths
import personal_platform as platform_kit


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def copy(src, dest):
    require(not dest.exists() and not dest.is_symlink(), "Refusing existing output "+dest.name)
    run("/bin/cp","-cR",src,dest)


def signed_helper(folder):
    # Check the tested build first. Re-sign a private copy for sandbox inheritance
    # before compiling the new digest into the application bridge.
    stage = Path(output(ROOT/"dev","engine","stage","codex","--offline",cwd=ROOT))
    source = stage/"Helpers/codex"
    notices = stage/"Resources/Licenses/Codex"
    receipt=json.loads((notices/"build.json").read_bytes())
    pin=json.loads((ROOT/"engines/engines.lock").read_bytes())["codex"]
    require(receipt["source"]==pin and digest(source)==receipt["files"]["codex"],"Unverified Codex stage")
    helper = folder/"codex"
    copy(source,helper)
    helper.chmod(0o755)
    run("codesign","--force","--sign","-","--timestamp=none","--identifier","dev.orangeagent.embedded-codex",
        "--entitlements",DESK/"config/model-helper.entitlements",helper)
    check_signature(helper)
    check_private_paths(helper)
    info=binary_info(helper)
    return helper,notices,dict(version=pin["version"],commit=pin["commit"],build_id=receipt["build_id"],
        unsigned_development_build=receipt["files"]["codex"],sha256=digest(helper),binary=info)


def distribution_backend(desk):
    pin=json.loads((desk/"config/packaged-backend.lock.json").read_bytes())
    catalog=json.loads((ROOT/"server/config/local-model.lock.json").read_bytes())
    require(pin["backend_commit"]==catalog["backend"]["commit"] and
            pin["gpu_enabled"] is False and pin["target"]=="llama-server","Unexpected distribution backend")
    folder=DESK/".local/packaged-backend"/pin["backend_commit"]
    backend=folder/"llama-server"
    require(folder.resolve()==folder and not backend.is_symlink() and
            json.loads((folder/"build.json").read_bytes())==pin and
            digest(backend)==pin["executable_sha256"],"Unverified packaged backend")
    reject_private_paths(backend.read_bytes(),ROOT)
    return backend


def service_programs(dest,desk):
    # Helpers signed for sandbox inheritance can only run under the app.
    # Select the original tested CLI builds independently, before signing
    # the desktop copies. Never change the application's entitlements.
    stage=Path(output(ROOT/"dev","engine","stage","codex","--offline",cwd=ROOT))
    contents=dest/"Contents"
    copy(stage,contents)
    helpers=contents/"Helpers"
    resources=contents/"Resources/OrangeModelService"
    resources.mkdir()
    staged=desk/".local/model-bundle"
    verify_bundle(staged)
    manifest=json.loads((staged/"manifest.json").read_bytes())
    require(manifest["test_model_included"] is False,"Weights are not shipped")
    copy(staged/"licenses",resources/"licenses")
    for name,source in (("orange-model-host",DESK/"target/debug/orange-model-host"),
                        ("llama-server",distribution_backend(desk))):
        program=helpers/name
        copy(source,program)
        reject_private_paths(program.read_bytes(),ROOT)
        program.chmod(0o755)
        sha=digest(program)
        require(sha==manifest["unsigned_sha256"][name],"Unverified standalone "+name)
        manifest["files"][name]=dict(sha256=sha,bytes=program.stat().st_size,executable=True)
        manifest["binaries"][name]=binary_info(program)
    codex=helpers/"codex"
    evidence=json.loads((contents/"Resources/Licenses/Codex/build.json").read_bytes())
    require(digest(codex)==evidence["files"]["codex"],"Standalone engine changed")
    check_private_paths(codex)
    binary_info(codex)
    for file in ("codex","llama-server","orange-model-host"):
        run("codesign","--verify","--strict",helpers/file)
    with tempfile.TemporaryDirectory(dir=WORK) as tmp:
        env={"HOME":tmp,"PATH":"/usr/bin:/bin"}
        for name in ("codex","llama-server"):
            run(helpers/name,"--version",env=env,cwd=tmp,timeout=20,
                stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
        probe=subprocess.run([helpers/"orange-model-host"],env=env,cwd=tmp,timeout=20,capture_output=True)
        require(probe.returncode==1 and b"usage: orange-model-host" in probe.stderr,
                "Standalone model supervisor could not start")
    atomic(resources/"manifest.json",manifest)
    return dict(model_manifest=digest(resources/"manifest.json"),codex=digest(codex),
                supervisor=digest(helpers/"orange-model-host"),backend=digest(helpers/"llama-server"))


def service_kit(dest,desk,tree,clean,previous=None):
    # An optional foreground command, never installed or launched by the app.
    dest.mkdir()
    programs=service_programs(dest,desk)
    binary=dest/"orange-agentd"
    copy(tree/"services/orange-agentd/README.md",dest/"README.md")
    if previous:
        service=previous["service"]
        require(programs==service["programs"] and service["protocol"]==1 and
                service["installed"] is False,"Background service inputs changed")
        binary.write_bytes(previous["daemon"])
        binary.chmod(0o755)
        verify_service(dest,service)
        require(binary_info(binary)==service["binary"],"Unexpected background service binary")
        return service
    target=WORK/"daemon-target"
    cargo=Path(output("rustup","which","--toolchain","1.98.1","cargo"))
    env=dict(clean,PATH=str(cargo.parent)+":"+clean["PATH"],CARGO_TARGET_DIR=str(target),
             CARGO_INCREMENTAL="0",ORANGE_MODEL_BUNDLE_SHA256=programs["model_manifest"],
             ORANGE_CODEX_BUILD_SHA256=programs["codex"],
             ZERO_AR_DATE="1",TZ="UTC",
             DYLD_FALLBACK_LIBRARY_PATH=str(cargo.parent.parent/"lib"))
    bind_sources(env,cargo,tree,"/orange-agent",external_target=target)
    run(cargo,"build","--manifest-path",tree/"Cargo.toml","-p","orange-agentd","--release",
        "--locked","--offline","--target","aarch64-apple-darwin",env=env,cwd=tree,timeout=1800)
    copy(target/"aarch64-apple-darwin/release"/binary.name,binary)
    reject_private_paths(binary.read_bytes(),tree,target,cargo.parent.parent)
    binary.chmod(0o755)
    run("codesign","--force","--sign","-","--timestamp=none","--identifier","dev.orangeagent.agentd",binary)
    run("codesign","--verify","--strict",binary)
    return dict(sha256=digest(binary),binary=binary_info(binary),programs=programs,protocol=1,installed=False)


def verify_service(folder,service):
    daemon=folder/"orange-agentd"
    require(digest(daemon)==service["sha256"],"Image changed the service")
    run("codesign","--verify","--strict",daemon)
    check_private_paths(folder/"Contents/Helpers/codex")
    for key,relative in (("model_manifest","Resources/OrangeModelService/manifest.json"),
                         ("codex","Helpers/codex"),("supervisor","Helpers/orange-model-host"),
                         ("backend","Helpers/llama-server")):
        require(digest(folder/"Contents"/relative)==service["programs"][key],"Image changed "+key)


def tools_kit(dest,desk):
    """Optional foreground loopback companion. No installation or launch."""
    dest.mkdir()
    items={}
    for name in ("Orange-Tools.command","orange-tools.py"):
        path=dest/name
        copy(desk/"scripts"/name,path)
        path.chmod(0o755 if name.endswith(".command") else 0o644)
        items[name]=digest(path)
    (dest/"SHA256SUMS").write_text("".join(f"{value}  {name}\n" for name,value in items.items()))
    return items


def project_kit(dest,desk,tree,epoch,previous=None):
    # The external runner retains a separate user-granted directory boundary.
    # The UI cannot use its own sandbox access as a runner pairing.
    release=runpy.run_path(str(desk/"scripts/package-project-runner.py"))
    engine=distribution_backend(desk)
    binary=previous["runner"] if previous else release["build"](tree,epoch,distribution=True)
    require(digest(engine).encode() in binary,"Project runner and inference backend pins differ")
    dest.mkdir()
    (dest/"bin").mkdir()
    (dest/"archives").mkdir()
    (dest/"orange-project").write_bytes(binary)
    copy(engine,dest/"bin/llama-server")
    copy(desk/"scripts/Orange-Project.command",dest/"Orange-Project.command")
    for file in ("orange-project","bin/llama-server","Orange-Project.command"):
        (dest/file).chmod(0o755)
    for file in ("orange-project","bin/llama-server"):
        binary_info(dest/file)
        run("codesign","--verify","--strict",dest/file)
        require((dest/file).stat().st_size<=32*1024*1024,"Project tool exceeds selection limit")
    copy(desk/"config/cargo-offline.json",dest/"archives/approved.json")
    pins=json.loads((dest/"archives/approved.json").read_bytes())
    cache=Path(os.getenv("CARGO_HOME",Path.home()/".cargo"))/"registry/cache"
    notices={}
    supplied=[]
    for label,expected in pins.items():
        require(re.fullmatch(r"[A-Za-z0-9_-]+-\d+\.\d+\.\d+",label),"Invalid crate name")
        f,=cache.glob("index.crates.io-*/"+label+".crate")
        require(digest(f)==expected,"Offline crate changed")
        copy(f,dest/"archives"/f.name)
        name,version=label.rsplit("-",1)
        supplied.append(release["cached_notice"](dict(name=name,version=version,checksum=expected),notices))
    atomic(dest/"archives/notices.json",supplied)
    for directory,inside in [("project-checks","examples"),("project-coding","coding"),("project-workspace","workspace"),("project-application","application"),
                              ("project-create","create"),("project-compile","compile")]:
        copy(desk/"examples"/directory,dest/inside)
    for doc in ("project-agent.md","portable-projects.md","codex-adapter.md"):
        copy(desk/"docs"/doc,dest/doc)
    copy(desk/"distribution/project-runner/Cargo.lock",dest/"Cargo.lock")
    copy(STAGED/"licenses",dest/"licenses")
    inventory=[]
    for dep in tomllib.loads((dest/"Cargo.lock").read_text())["package"]:
        if "source" not in dep:
            continue
        try:
            inventory.append(release["cached_notice"](dep,notices))
        except AssertionError as error:
            label=dep["name"]+"-"+dep["version"]
            if str(error)!=label+" license not found":
                raise
            inventory.append(dict(name=dep["name"],version=dep["version"],registry_checksum=dep["checksum"],
                                  notice_files=[],review_required=True))
    for name,data in notices.items():
        require(name.startswith("licenses/cargo/") and ".." not in Path(name).parts,"Invalid notice path")
        (dest/name).parent.mkdir(parents=True,exist_ok=True)
        (dest/name).write_bytes(data)
    atomic(dest/"licenses/inventory.json",dict(packages=inventory,development_only=True))
    ts=runpy.run_path(str(desk/"scripts/project_typescript.py"))
    ts["prepare"](dest)
    names=["orange-project","bin/llama-server"]+["archives/"+p.name for p in (dest/"archives").iterdir()]
    (dest/"PROGRAMS.sha256").write_text("".join(f"{digest(dest/n)}  {n}\n" for n in sorted(names)))
    pins={"OrangeProjectManifest":digest(dest/"PROGRAMS.sha256"),"OrangeProjectLauncher":digest(dest/"Orange-Project.command")}
    if previous:
        require(pins==previous["project"],"Rebuilt runner manifest differs from the pinned image")
    return pins


def probe(app, helper_digest, project_pins, dev):
    contents=app/"Contents"
    helper=contents/"Helpers/codex"
    require(digest(helper)==helper_digest,"Embedded helper changed")
    check_signature(helper)
    info=plistlib.loads((contents/"Info.plist").read_bytes())
    require(all(info.get(k)==v for k,v in project_pins.items()),"Wrong project program pins")
    report=dev["inspect"](app)
    env=dict(PATH="/usr/bin:/bin",HOME=os.environ["HOME"],ORANGE_AGENT_VERIFY_ENGINE="1")
    result=subprocess.run([contents/"MacOS"/info["CFBundleExecutable"]],env=env,cwd="/private/tmp",
                          capture_output=True,text=True,timeout=70)
    match=re.search(r"ORANGE_ENGINE_VERIFIED (codex\.text\.v1\.[a-f0-9]{64})",result.stdout)
    if result.returncode or not match:
        print((result.stdout+"\n"+result.stderr)[-1600:],file=sys.stderr)
        raise ValueError("Sandboxed Codex probe failed")
    return dict(report,engine_profile=match[1])


def check_ui_delta(source,commit):
    """Only the Mac client, packaging wrapper, docs and checks may have changed."""
    require(bool(re.fullmatch(r"[0-9a-f]{40}",source)),"Invalid native source")
    run("git","merge-base","--is-ancestor",source,commit,cwd=ROOT)
    names=subprocess.check_output(["git","diff","--no-renames","--name-only","-z",source,commit],cwd=ROOT)
    for raw in names.split(b"\0"):
        if not raw:
            continue
        path=raw.decode("utf-8")
        require(path=="scripts/package_personal_mac.py" or re.fullmatch(
            r"apps/desktop/(?:docs/.+\.md|scripts/check-[\w-]+\.(?:py|swift)|apps/desktop/"
            r"(?:(?:lib|test|acceptance)/.+\.dart|macos/Runner/\w+\.swift|pubspec\.yaml))",
            path),"Native reuse refused for "+path)


def prior_programs(pin,commit,platform,scratch):
    # A caller pins the trusted local receipt, never a mutable "latest" image.
    # Read two executables only. Rebuild helpers, licenses and manifests, and
    # compare all program pins again before allowing the new app to use them.
    require(bool(re.fullmatch(r"[0-9a-f]{64}",pin)),"Expected the prior receipt SHA-256")
    series = desktop_version().split('+')[0]
    candidates=[p for p in OUT.glob(f"Orange-Agent-{series}-*-macOS-arm64-*.json")
                if not p.is_symlink() and p.is_file() and digest(p)==pin]
    require(len(candidates)==1,"Expected one pinned development receipt")
    receipt=candidates[0]
    payload=receipt.read_bytes()
    require(hashlib.sha256(payload).hexdigest()==pin,"Prior receipt changed")
    old=json.loads(payload)
    require(old["development_only"] is True and old["weights_included"] is False and
            old["platform"]==platform,"Prior personal kit is incompatible")
    check_ui_delta(old["commit"],commit)
    image=receipt.with_suffix(".dmg")
    require(not image.is_symlink() and digest(image)==old["sha256"],"Prior image digest changed")
    mount=scratch/"prior"
    mount.mkdir()
    run("hdiutil","attach","-quiet","-readonly","-nobrowse","-noautoopen","-mountpoint",mount,image,timeout=90)
    try:
        project=mount/"Orange-Project"
        service=mount/"Orange-Service"
        runner=project/"orange-project"
        daemon=service/"orange-agentd"
        require(all(p.resolve()==p and p.is_file() for p in (runner,daemon)),"Linked prior tool")
        require(digest(project/"PROGRAMS.sha256")==old["project"]["OrangeProjectManifest"] and
                digest(daemon)==old["service"]["sha256"],"Prior native programs changed")
        for p in (runner,daemon):
            run("codesign","--verify","--strict",p)
            reject_private_paths(p.read_bytes(),ROOT)
        return dict(runner=runner.read_bytes(),daemon=daemon.read_bytes(),service=old["service"],
                    project=old["project"],source=old["commit"])
    finally:
        run("hdiutil","detach",mount,timeout=90)


def make(reuse=None):
    require(sys.platform=="darwin" and os.uname().machine=="arm64" and __debug__,"Requires Apple Silicon and Python assertions")
    commit=output("git","rev-parse","HEAD",cwd=ROOT)
    require(not output("git","status","--porcelain","--","apps/desktop","core","engines","dev","services/orange-agentd","scripts/engine.py","scripts/package_personal_mac.py","scripts/personal_platform.py","scripts/personal_version.py",cwd=ROOT),"Commit and review inputs first")
    platform_archive,platform=platform_kit.paired()
    verify_bundle(STAGED)
    require(not any(STAGED.glob("*.gguf")),"Model weights must remain separate")
    require(shutil.disk_usage(WORK).free>20*1024**3,"Not enough build space")
    version=desktop_version()
    label=f"Orange-Agent-{version.replace('+','-')}-macOS-arm64-{commit[:8]}"
    receipt=OUT/(label+".json")
    target=OUT/(label+".dmg")
    if target.exists() or receipt.exists():
        saved=json.loads(receipt.read_bytes())
        require(saved["commit"]==commit and saved["sha256"]==digest(target) and saved["platform"]==platform,"Existing output not verified")
        print(target)
        return
    scratch=Path(tempfile.mkdtemp(dir=WORK,prefix="mac-"))
    try:
        tree=scratch/"source"
        export(tree,commit,"desktop")
        desk=tree/"apps/desktop"
        (desk/"docs").mkdir()
        for name in ("project-agent.md","portable-projects.md","codex-adapter.md","mac-development.md"):
            (desk/"docs"/name).write_bytes(subprocess.check_output(
                ["git","show",commit+":apps/desktop/docs/"+name],cwd=ROOT))
        (desk/".local").mkdir()
        for name in ("toolchains","pub-cache","model-bundle"):
            copy(DESK/".local"/name,desk/".local"/name)
        volume=scratch/"volume"
        volume.mkdir()
        platform_dir=volume/"Orange-Platform"
        platform_dir.mkdir()
        copy(platform_archive,platform_dir/platform_archive.name)
        (platform_dir/"SHA256SUMS").write_text(platform["sha256"]+"  "+platform_archive.name+"\n")
        helper,notices,engine=signed_helper(scratch)
        (desk/".local/embedded-codex.sha256").write_text(engine["sha256"]+"\n")
        epoch=output("git","show","-s","--format=%ct",commit,cwd=ROOT)
        previous=prior_programs(reuse,commit,platform,scratch) if reuse else None
        project_pins=project_kit(volume/"Orange-Project",desk,tree,epoch,previous)
        tools=tools_kit(volume/"Orange-Tools",desk)
        env={k:v for k,v in os.environ.items() if not k.startswith(("ORANGE_","CODEX_"))}
        env.update(ORANGE_CODEX_BUILD_SHA256=engine["sha256"],SOURCE_DATE_EPOCH=epoch,
                   CARGO_BUILD_JOBS="2",CARGO_NET_OFFLINE="true",RUSTUP_TOOLCHAIN="1.98.1",FLUTTER_SUPPRESS_ANALYTICS="true")
        env.pop("CARGO_TARGET_DIR",None)
        service=service_kit(volume/"Orange-Service",desk,tree,env,previous)
        run(sys.executable,"-B",desk/"scripts/package-desktop-release.py","--build-checkout",
            env=env,cwd=desk,timeout=1800)
        product,=(desk/"apps/desktop/build/macos/Build/Products/Release").glob("*.app")
        app=volume/"Orange Agent.app"
        product.rename(app)
        contents=app/"Contents"
        copy(helper,contents/"Helpers/codex")
        license_dir=contents/"Resources/Licenses"
        license_dir.mkdir(exist_ok=True)
        copy(notices,license_dir/"Codex")
        atomic(license_dir/"Codex/embedded.json",engine)
        info=contents/"Info.plist"
        metadata=plistlib.loads(info.read_bytes())
        require(f"{metadata['CFBundleShortVersionString']}+{metadata['CFBundleVersion']}"==version,"App version drift")
        metadata.update(project_pins)
        info.write_bytes(plistlib.dumps(metadata))
        # Only this local, Codex-enabled build needs a loopback Responses/MCP listener.
        ent=plistlib.loads((desk/"apps/desktop/macos/Runner/Release.entitlements").read_bytes())
        ent["com.apple.security.network.server"]=True
        policy=scratch/"engine-app.plist"
        policy.write_bytes(plistlib.dumps(ent))
        run("codesign","--force","--sign","-","--timestamp=none","--entitlements",policy,app)
        dev=runpy.run_path(str(DESK/"scripts/package-desktop-release.py"))
        report=probe(app,engine["sha256"],project_pins,dev)
        (volume/"安装说明.txt").write_text((desk/"docs/mac-development.md").read_text())
        (volume/"Applications").symlink_to("/Applications")
        image=scratch/(label+".dmg")
        run("hdiutil","create","-quiet","-fs","HFS+","-format","UDZO","-volname",
            "Orange Agent","-srcfolder",volume,image,timeout=480)
        run("hdiutil","verify","-quiet",image,timeout=160)
        mount=scratch/"mounted"
        mount.mkdir()
        run("hdiutil","attach","-readonly","-nobrowse","-noautoopen","-mountpoint",mount,image,timeout=90)
        try:
            mounted=mount/app.name
            run("codesign","--verify","--deep","--strict",mounted)
            require(digest(mounted/"Contents/Helpers/codex")==engine["sha256"],"Image changed engine")
            verify_service(mount/"Orange-Service",service)
            for name,sha in tools.items():
                require(digest(mount/"Orange-Tools"/name)==sha,"Image changed "+name)
            run("shasum","-a","256","-c","SHA256SUMS",cwd=mount/"Orange-Tools",stdout=subprocess.DEVNULL)
            require(digest(mount/"Orange-Platform"/platform_archive.name)==platform["sha256"],"Image changed service archive")
            require(report["worker_pin"]["archive_sha256"]==platform["sha256"],"Application and platform differ")
            kit=mount/"Orange-Project"
            require(digest(kit/"Orange-Project.command")==project_pins["OrangeProjectLauncher"] and
                    digest(kit/"PROGRAMS.sha256")==project_pins["OrangeProjectManifest"],"Image changed runner")
            run("shasum","-a","256","-c","PROGRAMS.sha256",cwd=kit,stdout=subprocess.DEVNULL)
        finally:
            run("hdiutil","detach",mount,timeout=90)
        require(output("git","rev-parse","HEAD",cwd=ROOT)==commit,"Source moved during packaging")
        image.rename(target)
        atomic(receipt,dict(commit=commit,version=version,sha256=digest(target),bytes=target.stat().st_size,
               engine=engine,project=project_pins,tools=tools,service=service,platform=platform,verification=report,development_only=True,
               independent_clean_install=False,weights_included=False,
               reused_native=dict(receipt=reuse,source=previous["source"]) if previous else None))
        print(target)
    except BaseException:
        print("Private build diagnostics retained at",scratch,file=sys.stderr)
        raise
    else:
        shutil.rmtree(scratch)


if __name__=="__main__":
    cli=argparse.ArgumentParser(description=__doc__)
    mode=cli.add_mutually_exclusive_group()
    mode.add_argument("--bind-platform",type=Path,help="Verify a local package-personal-service.py receipt and update the Worker pin before committing")
    mode.add_argument("--reuse-native-receipt",metavar="SHA256",help="For UI-only changes, pin a previous local receipt to reuse its verified daemon and project runner")
    args=cli.parse_args()
    os.umask(0o077)
    WORK.mkdir(exist_ok=True,parents=True)
    OUT.mkdir(exist_ok=True,parents=True)
    with (WORK/"package.lock").open("a") as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        if args.bind_platform:
            platform_kit.bind(args.bind_platform)
        else:
            make(args.reuse_native_receipt)
