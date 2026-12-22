#!/usr/bin/env python3.12
"""Build isolated SDK packages twice, install the exact archives and exercise all three clients."""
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
from account_sdk_acceptance import golden
from owned_postgres import database
from sdk_release import create as release_manifest, verify as verify_release

ROOT=Path(__file__).resolve().parents[1]
def sha(path):
    with path.open("rb") as stream:return hashlib.file_digest(stream,"sha256").hexdigest()

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--npm-cache",required=True,type=Path)
    parser.add_argument("--wheelhouse",required=True,type=Path)
    parser.add_argument("--environment",type=Path,help="Enable the real local PostgreSQL / User API fixture")
    parser.add_argument("--prior-release",type=Path,help="Install the previous three SDK archives for an actual N-1 client check on the live User API")
    parser.add_argument("--prior-sha256",help="Expected previous release manifest digest")
    parser.add_argument("--legacy-server",action="store_true",help="Also build and exercise the unchanged service from the verified previous release")
    parser.add_argument("--personal-platform",type=Path,help="Use an installed platform archive for two independently funded personal customers")
    parser.add_argument("--personal-platform-sha256",help="Expected SHA-256 of the installed personal platform archive")
    parser.add_argument("--settled-earnings",action="store_true",help="Exercise all three installed SDKs on two actual 0.5B settlements")
    parser.add_argument("--pre-earnings-platform",type=Path,help="Prove that 0.3 clients do not fall back on a schema 111 User API")
    parser.add_argument("--pre-earnings-sha256")
    args=parser.parse_args()
    if bool(args.pre_earnings_platform)!=bool(args.pre_earnings_sha256) or (args.pre_earnings_platform and not args.prior_release):
        parser.error("The absent-earnings compatibility check requires the pinned server and previous SDK archives")
    if bool(args.personal_platform)!=bool(args.personal_platform_sha256) or (args.personal_platform and not args.settled_earnings):
        parser.error("Personal platform verification requires the locked archive, its SHA-256, and --settled-earnings")
    if args.settled_earnings and not args.environment:parser.error("Settled earnings require the development environment")
    if args.legacy_server and not args.prior_release:parser.error("A fixed prior release is required for the legacy server")
    if bool(args.prior_release)!=bool(args.prior_sha256) or (args.prior_release and not args.environment):
        parser.error("The previous manifest and its digest require the real local environment")
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):
        raise ValueError("SDK qualification requires the committed source")
    commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    subprocess.run([sys.executable,"scripts/generate-account-sdk.py","--check"],cwd=ROOT,check=True)
    lock=json.loads((ROOT/"sdk/toolchain.lock.json").read_bytes())
    wheel=args.wheelhouse.resolve(strict=True)/lock["build_wheel"]
    if sha(wheel)!=lock["build_wheel_sha256"]:raise ValueError("Build wheel digest mismatch")
    cache=args.npm_cache.resolve(strict=True)
    node=Path(shutil.which("node") or "node")
    if subprocess.check_output([node,"--version"],text=True).strip()!="v"+lock["node"]:
        node=Path.home()/".nvm/versions/node"/("v"+lock["node"])/"bin/node"
    assert subprocess.check_output([node,"--version"],text=True).strip()=="v"+lock["node"]
    assert ".".join(map(str,sys.version_info[:3]))==lock["python"]
    uv=shutil.which("uv");assert subprocess.check_output([uv,"--version"],text=True).split()[1]==lock["uv"]
    rustup=shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup"
    cargo=Path(subprocess.check_output([rustup,"which","--toolchain",lock["rust"],"cargo"],text=True).strip())
    base=ROOT/".local/account-sdk"/commit;base.mkdir(parents=True,exist_ok=True)
    env=dict(os.environ,PATH=os.pathsep.join([str(cargo.parent),str(node.parent),os.environ["PATH"]]),CARGO_NET_OFFLINE="true",
             PYTHONDONTWRITEBYTECODE="1",SOURCE_DATE_EPOCH="1704067200",UV_CACHE_DIR=str(base.parent/"uv-cache"),
             npm_config_cache=str(cache),npm_config_registry="https://registry.npmjs.org",npm_config_audit="false",npm_config_fund="false")
    npm=node.parent/"npm"
    def run(command,cwd,stdout=None):subprocess.run(command,cwd=cwd,env=env,check=True,stdout=stdout)
    with tempfile.TemporaryDirectory(prefix="qualification-",dir=base) as temp:
        tmp=Path(temp);source=tmp/"sdk-source.tar"
        run(["git","archive","--format=tar","-o",source,commit,"sdk"],ROOT)
        inputs=tmp/"wheelhouse";inputs.mkdir();shutil.copyfile(wheel,inputs/wheel.name)
        built=[]
        for i in range(2):
            stage=tmp/str(i);stage.mkdir();dist=stage/"dist";dist.mkdir()
            with tarfile.open(source) as src:src.extractall(stage,filter="data")
            sdk=stage/"sdk"
            run([cargo,"package","--offline","--locked","--no-verify","--target-dir",stage/"cargo"],sdk/"rust")
            crate,=(stage/"cargo/package").glob("*.crate");shutil.copyfile(crate,dist/crate.name)
            run([uv,"build","--wheel","--offline","--no-index","--find-links",inputs,"--no-python-downloads","--python",sys.executable,"--out-dir",dist],sdk/"python")
            run([npm,"ci","--offline","--ignore-scripts"],sdk/"typescript")
            run([npm,"run","build"],sdk/"typescript")
            run([npm,"pack","--offline","--ignore-scripts","--pack-destination",dist],sdk/"typescript")
            artifacts={p.name:sha(p) for p in dist.iterdir() if p.is_file() and p.suffix in {".crate",".whl",".tgz"}}
            assert len(artifacts)==3;built.append(artifacts)
        if built[0]!=built[1]:raise ValueError("SDK archives differ across clean builds")
        for name,digest in built[0].items():
            artifact=base/name
            if artifact.exists() and sha(artifact)!=digest:raise ValueError("Retained SDK archive changed")
            if not artifact.exists():os.link(tmp/"0/dist"/name,artifact)
        (base/"reproducible-builds.json").write_text(json.dumps(dict(source=commit,builds=built,toolchain=lock),indent=2)+"\n")
        release=base/"orange-sdk-release.v1.json"
        manifest_data=release_manifest(ROOT,base,commit,built)
        if release.exists() and release.read_bytes()!=manifest_data:raise ValueError("Existing source release manifest differs")
        if not release.exists():
            pending=tmp/"manifest.json";pending.write_bytes(manifest_data);os.link(pending,release)
        manifest_hash=hashlib.sha256(manifest_data).hexdigest()
        current=verify_release(release,manifest_hash)
        rejected=json.loads(subprocess.check_output([sys.executable,ROOT/"scripts/check-sdk-receipt-errors.py","--manifest",release,"--sha256",manifest_hash],env=env))
        def installed_clients(archives,receipt,fixtures,install):
            install.mkdir()
            owned={}
            for language,spec in receipt["artifacts"].items():
                pinned=install/spec["filename"]
                shutil.copyfile(archives/spec["filename"],pinned)
                if sha(pinned)!=spec["sha256"]:raise ValueError("SDK archive changed before installation")
                owned[language]=pinned
            with tarfile.open(owned["rust"]) as c:c.extractall(install,filter="data")
            rust=install/"driver";(rust/"src").mkdir(parents=True)
            for file,dest in [("rust-client.rs","src/main.rs"),("rust-client.lock","Cargo.lock"),("rust-client.toml","Cargo.toml")]:
                shutil.copy2(fixtures/file,rust/dest)
            target=Path(env.get("CARGO_TARGET_DIR",base.parent/"driver-target")).resolve()
            run([cargo,"build","--offline","--locked","--target-dir",target],rust)
            exe=install/"rust-client";shutil.copy2(target/"debug/orange-sdk-acceptance",exe)
            run([uv,"venv","--offline","--no-python-downloads","--python",sys.executable,install/"venv"],install)
            python=install/("venv/Scripts/python.exe" if os.name=="nt" else "venv/bin/python")
            run([uv,"pip","install","--offline","--no-index","--no-deps","--python",python,owned["python"]],install)
            run([npm,"install","--offline","--no-package-lock","--ignore-scripts",owned["typescript"]],install)
            ts=install/"typescript-client.mjs";shutil.copyfile(fixtures/"typescript-client.mjs",ts)
            return dict(rust=[str(exe)],python=[str(python),"-I",str(fixtures/"python_client.py")],typescript=[str(node),str(ts)])
        install=tmp/"installed"
        commands=installed_clients(base,current,ROOT/"sdk/fixtures",install)
        report=golden(commands)
        report["receipt_checks"]=rejected
        print(json.dumps(dict(installed_sdk_checks=report)),flush=True)
        (base/"installed-clients.json").write_text(json.dumps(dict(source=commit,archives=built[0],qualification=report),indent=2)+"\n")
        if args.environment:
            private=args.environment.resolve(strict=True)
            drivers={"current":commands}
            if args.prior_release:
                previous=args.prior_release.resolve(strict=True)
                prior=verify_release(previous,args.prior_sha256)
                assert prior["version"] in ("0.1.0","0.2.0") and prior["source"]!=commit
                subprocess.run(["git","merge-base","--is-ancestor",prior["source"],commit],cwd=ROOT,check=True)
                fixtures=tmp/"previous-fixtures";fixtures.mkdir()
                for name in ["rust-client.rs","rust-client.toml","rust-client.lock","typescript-client.mjs","python_client.py"]:
                    data=subprocess.check_output(["git","show",prior["source"]+":sdk/fixtures/"+name],cwd=ROOT)
                    (fixtures/name).write_bytes(data)
                drivers["previous"]=installed_clients(previous.parent,prior,fixtures,tmp/"prior-installed")
            cfg=install/"driver.json";cfg.write_text(json.dumps({**drivers, "prior_version":prior["version"]} if args.prior_release else drivers))
            if args.pre_earnings_platform:
                script=[sys.executable,"scripts/check-sdk-income-downgrade.py","--drivers",cfg,"--environment",private,
                        "--previous-platform",args.pre_earnings_platform.resolve(strict=True),"--sha256",args.pre_earnings_sha256]
                observation=subprocess.check_output(script,cwd=ROOT,env=env,text=True,timeout=180)
                print(observation,end="",flush=True)
                report["absent_earnings_endpoint"]=json.loads(observation.splitlines()[-1])
            case="personal_key_cases::released_clients_read_scoped_accounts_and_observe_revocation"
            def test_service(source,driver):
                with database(private/"database-url","orange_sdk_") as (_,url):
                    owned_env=dict(env,ORANGE_TEST_USER_CONFIG_FILE=str(private/"identity/user-config.json"),ORANGE_TEST_DATABASE_URL=url,
                                   ORANGE_SDK_DRIVER_CONFIG=str(cfg),ORANGE_SDK_PYTHON=str(driver))
                    if source!=ROOT:
                        owned_env["CARGO_TARGET_DIR"]=str(tmp/"prior-service-target")
                    cmd=[cargo,"test","--offline","--locked","-p","orange-control-plane","--features","account-sdk-tests","--test","user_identity",case,"--","--exact"]
                    outcome=subprocess.run(cmd,cwd=source,env=owned_env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
                    print(outcome.stdout,flush=True)
                    outcome.check_returncode()
                    if case+" ... ok" not in outcome.stdout or "1 passed; 0 failed" not in outcome.stdout:
                        raise ValueError("Missing live service compatibility evidence")
            test_service(ROOT,sys.executable)
            if args.legacy_server:
                # Both sources and old distribution identities are fixed by the reviewed release manifest.
                previous_source=tmp/"legacy-server"
                previous_source.mkdir()
                archive=tmp/"legacy-server.tar"
                run(["git","archive","--format=tar","-o",archive,prior["source"]],ROOT)
                with tarfile.open(archive) as tar:tar.extractall(previous_source,filter="data")
                test_service(previous_source,ROOT/"scripts/sdk_legacy_service_driver.py")
                active=json.loads((install/"legacy-authorized.json").read_bytes())
                revoked=json.loads((install/"legacy-revoked.json").read_bytes())
                unversioned=prior["version"]=="0.1.0"
                assert active["legacy_server"]==active["strict_legacy_successes_refused"]==unversioned
                assert active["negotiated_v1"]!=unversioned
                assert active["languages"]==revoked["languages"]==sorted(commands) and revoked["legacy_server"]==unversioned and revoked["revoked"]
                report["legacy_service"]=dict(source=prior["source"],authorized=active,revoked=revoked)
            if args.settled_earnings:
                def check_orders(binary, *options):
                    return subprocess.run([sys.executable,"scripts/check-small-text-journeys.py","--environment",private,
                        "--income-sdks",cfg,"--user-api",binary,*options],cwd=ROOT,env=env,text=True,
                        stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=2400)
                if args.personal_platform:
                    from verified_platform_archive import unpack_archive
                    with unpack_archive(args.personal_platform.resolve(strict=True),args.personal_platform_sha256) as platform_root:
                        probe=check_orders(platform_root/"bin/orange-user-api","--personal-only")
                else:
                    target=Path(env.get("CARGO_TARGET_DIR",base.parent/"service-target")).resolve()
                    run([cargo,"build","--locked","--offline","-p","orange-control-plane","--bin","orange-user-api","--target-dir",target],ROOT)
                    probe=check_orders(target/"debug/orange-user-api")
                print(probe.stdout,end="",flush=True)
                if probe.returncode==77:raise SystemExit(77)
                probe.check_returncode()
                result,=[json.loads(line)["settled_sdk_earnings"] for line in probe.stdout.splitlines() if line.startswith('{"settled_sdk_earnings":')]
                assert result["languages"]==sorted(commands) and result["settled_jobs"]==2 and result["revoked_keys_refused"]
                report["settled_earnings"]=result
            report["real_user_api"]=True
            if args.prior_release:
                report["previous_sdk"]={"version":prior["version"],"manifest_sha256":args.prior_sha256,"languages":sorted(drivers["previous"]),"live_reads_and_revocation":True}
        assert release.is_file() and sha(release)==manifest_hash
        print(json.dumps(dict(source=commit,archives=built[0],identical_builds=2,release_manifest=release.name,release_sha256=manifest_hash,contract=json.loads((ROOT/"sdk/contracts.lock.json").read_bytes()),qualification=report)),flush=True)

if __name__=="__main__":main()
