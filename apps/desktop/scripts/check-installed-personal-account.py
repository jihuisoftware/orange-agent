#!/usr/bin/env python3
"""Read real account data through an extracted macOS bridge and extracted user API."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile

from environment import ROOT
from desktop_release_receipts import for_source,verified_variants


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def unpack(repo, kind, target, receipt=None, packages=None):
    source = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
    directory = packages or repo / ".local" / (kind + "-distributions")
    record = for_source(directory,source,receipt)
    checksum=record["sha256"]
    prefix="orange-"+kind+"-macos-arm64-"
    if not re.fullmatch("[a-f0-9]{64}",checksum) or record["archive"]!=prefix+checksum[:16]+".tar.gz":
        raise ValueError("Unexpected archive identity")
    archive=directory/record["archive"]
    builds = record["clean_builds"] if kind == "desktop" else record["identical_archives"]
    if builds!=2 or archive.is_symlink():raise ValueError("Expected two clean builds and a regular archive")
    with archive.open("rb") as stream:
        if hashlib.file_digest(stream,"sha256").hexdigest()!=checksum:raise ValueError("Changed local "+kind+" archive")
        stream.seek(0)
        with tarfile.open(fileobj=stream,mode="r:gz") as bundle:bundle.extractall(target,filter="data")
    print(kind, source, record["sha256"], flush=True)
    return record


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--server-repo", type=Path, required=True)
    parser.add_argument("--environment", type=Path, required=True)
    parser.add_argument("--native-app", action="store_true")
    parser.add_argument("--desktop-repo",type=Path,default=ROOT,help="Desktop checkout selected for the actual package")
    parser.add_argument("--desktop-receipt",type=Path,help="Retained two-build receipt for the selected source")
    parser.add_argument("--desktop-packages",type=Path,help="Content-addressed archive directory for that receipt")
    parser.add_argument("--budget-closure",action="store_true")
    args = parser.parse_args()
    if bool(args.desktop_receipt)!=bool(args.desktop_packages):parser.error("Provide both the desktop receipt and package directory")
    desktop_repo=args.desktop_repo.resolve(strict=True)
    server = args.server_repo.resolve(strict=True)
    with tempfile.TemporaryDirectory() as workspace:
        tmp = Path(workspace)
        api = unpack(server, "platform", tmp / "api")
        binary = tmp / "api/orange-platform/bin/orange-user-api"
        if any(build["orange-user-api"] != digest(binary) for build in api["two_native_builds"]):
            raise ValueError("Installed user API differs from a clean build")
        source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=desktop_repo,text=True).strip()
        directory=args.desktop_packages or desktop_repo/".local/desktop-distributions"
        candidates=verified_variants(directory,source,args.desktop_receipt)
        command=[sys.executable,desktop_repo/"scripts/check-personal-account-live.py","--server-repo",server,"--server-binary",binary,"--environment",args.environment.resolve()]
        if args.budget_closure:command.append("--budget-closure")
        observed=[]
        for index,(proof,selected) in enumerate(candidates):
            folder=tmp/("desktop-"+str(index))
            desktop=unpack(desktop_repo,"desktop",folder,proof,directory)
            if desktop!=selected:raise ValueError("Selected receipt changed during verification")
            app,=folder.glob("*.app")
            subprocess.run(["codesign","--verify","--deep","--strict",app],check=True)
            bridge=app/"Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge"
            probe=json.loads(subprocess.check_output([app/"Contents/MacOS/orange_desktop","--verify-installation"]))
            if probe!=desktop["verification"]["bridge_probe"]:raise ValueError("Extracted installation probe differs from build")
            subprocess.run([*command,"--bridge",bridge],check=True)
            manifest=app/"Contents/Resources/OrangeModelService/manifest.json"
            component=json.loads(manifest.read_bytes())
            helper=digest(app/"Contents/Helpers/orange-model-host")
            if component["runtime_commit"]!=desktop["verification"]["runtime_commit"] or helper!=component["files"]["orange-model-host"]["sha256"]:
                raise ValueError("Different runtime or model helper in installed app")
            observed.append(dict(archive_sha256=desktop["sha256"],model_manifest_sha256=digest(manifest),model_helper_sha256=helper,bridge_sha256=digest(bridge)))
        print(json.dumps(dict(tested_desktop_source=source,installed_variants=observed)),flush=True)
        if args.native_app:
            subprocess.run([*command, "--native-app"], check=True)
        print("PASS installed account framework and installed user API with real PostgreSQL")


if __name__ == "__main__":
    main()
