#!/usr/bin/env python3.12
"""Independently compile the shared calendar on CPU and optionally compare its slots against a real User API."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib
from calendar_interop import local_calendar
from checkpoint_runtime_source import unpack_runtime
from shared_runtime_exports import verified_exports

ROOT=Path(__file__).resolve().parents[1]

def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,help="Enable the real local User API comparison with this development environment")
    cli.add_argument("--bin-directory",type=Path,help="Explicit User API binary directory; default uses the exact verified platform archive")
    cli.add_argument("--web-repo",type=Path,help="Also exercise the pinned static site in local Chrome")
    cli.add_argument("--static-site",type=Path)
    cli.add_argument("--consent",action="store_true",help="Verify local private schedule consent and v39 upgrade with the CLI built from the archive")
    cli.add_argument("--occurrences",action="store_true",help="Verify atomic local Run links and ensure old saved consents remain inactive after migration")
    args=cli.parse_args()
    if (args.bin_directory or args.web_repo) and not args.environment:cli.error("The real service requires its environment")
    if args.static_site and not args.web_repo:cli.error("An installed site requires the Web checkout")
    commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):raise ValueError("Commit the calendar release inputs")
    directory=ROOT/".local/calendar-releases"/commit;directory.mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=directory,prefix="independent-") as raw:
        temp=Path(raw);archive,digest=verified_exports(ROOT,commit,temp,directory)
        source=unpack_runtime(archive,digest,temp/"standalone",ROOT)
        toolchain=(ROOT/"rust-toolchain.toml").read_text()
        channel=tomllib.loads(toolchain)["toolchain"]["channel"]
        cargo=Path(subprocess.check_output([shutil.which("rustup") or "/opt/homebrew/opt/rustup/bin/rustup","which","--toolchain",channel,"cargo"],text=True).strip())
        target=temp/"target";env=dict(os.environ,PATH=str(cargo.parent)+os.pathsep+os.environ["PATH"],CARGO_NET_OFFLINE="true",CARGO_TARGET_DIR=str(target))
        subprocess.run([cargo,"test","--locked","--offline","-p","orange-agent-runtime","--lib","calendar::tests"],cwd=source,env=env,check=True)
        if args.consent or args.occurrences:
            subprocess.run([cargo,"test","--locked","--offline","-p","orange-agent-runtime","--lib","schedules::tests"],cwd=source,env=env,check=True)
        subprocess.run([cargo,"build","--locked","--offline","-p","orange-agent-runtime","--example","local-agent"],cwd=source,env=env,check=True)
        binary=target/"debug/examples"/("local-agent.exe" if os.name=="nt" else "local-agent")
        vectors=json.loads((source/"contracts/fixtures/calendar-interop.v1.json").read_bytes());rows=local_calendar(binary,vectors)
        if args.consent:
            subprocess.run([sys.executable,"scripts/check-local-schedule-consent.py","--current-cli",binary],cwd=ROOT,env=env,check=True)
        if args.occurrences:
            subprocess.run([sys.executable,"scripts/check-local-occurrence-upgrade.py","--current-cli",binary],cwd=ROOT,env=env,check=True)
        if args.environment:
            command=[sys.executable,"scripts/check-schedule-calendar.py","--environment",args.environment.resolve(strict=True),"--local-agent",binary]
            for flag,value in [("--bin-directory",args.bin_directory),("--web-repo",args.web_repo),("--static-site",args.static_site)]:
                if value:command.extend([flag,value.resolve(strict=True)])
            subprocess.run(command,cwd=ROOT,env=env,check=True)
        print(json.dumps(dict(runtime_source=commit,archive=archive.name,archive_sha256=digest,identical_sources=2,calendar_cases=len(rows),
                              tzdb_version=vectors["tzdb_version"],empty_workdir_unchanged=True,model_launched=False,real_api=bool(args.environment),consent_verified=args.consent,occurrence_upgrade_verified=args.occurrences)),flush=True)
if __name__=="__main__":main()
