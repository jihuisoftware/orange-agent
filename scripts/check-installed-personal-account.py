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
from desktop_release_receipts import for_source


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
        desktop = unpack(desktop_repo, "desktop", tmp / "desktop", args.desktop_receipt,args.desktop_packages)
        app, = (tmp / "desktop").glob("*.app")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        binary = tmp / "api/orange-platform/bin/orange-user-api"
        if any(build["orange-user-api"] != digest(binary) for build in api["two_native_builds"]):
            raise ValueError("Extracted user API differs from its two inspected builds")
        bridge = app / "Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge"
        if not bridge.resolve(strict=True).is_relative_to(app.resolve(strict=True)):
            raise ValueError("Desktop framework outside extracted application")
        installed = json.loads(subprocess.check_output([app / "Contents/MacOS/orange_desktop", "--verify-installation"]))
        if installed != desktop["verification"]["bridge_probe"]:
            raise ValueError("Extracted installation probe differs from build")
        command = [sys.executable, desktop_repo / "scripts/check-personal-account-live.py",
                   "--server-repo", server, "--server-binary", binary, "--environment", args.environment.resolve()]
        if args.budget_closure:command.append("--budget-closure")
        subprocess.run([*command, "--bridge", bridge], check=True)
        if args.native_app:
            subprocess.run([*command, "--native-app"], check=True)
        print("PASS installed account framework and installed user API with real PostgreSQL")


if __name__ == "__main__":
    main()
