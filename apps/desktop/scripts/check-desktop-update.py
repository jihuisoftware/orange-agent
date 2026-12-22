#!/usr/bin/env python3.12
"""Offline macOS update policy verification, using only disposable archive copies."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile

from desktop_update_policy import policy, ROOT


def main():
    if not __debug__:
        raise RuntimeError("Assertions required")
    parser=argparse.ArgumentParser()
    parser.add_argument("archives",type=Path)
    parser.add_argument("--app", type=Path)
    args=parser.parse_args()
    pins=policy()
    with tempfile.TemporaryDirectory(prefix="oa-signed-update-",dir="/private/tmp") as tmp:
        work=Path(tmp).resolve()
        tool=work/"check"
        runner=ROOT/"apps/desktop/macos/Runner"
        subprocess.run(["xcrun","swiftc","-warnings-as-errors","-module-cache-path",work/"swift",
                        runner/"WorkerInspection.swift",runner/"DesktopUpdate.swift",
                        ROOT/"scripts/check-desktop-update.swift","-o",tool],check=True,timeout=140)
        config=work/"policy.json"
        config.write_text(json.dumps(pins))
        argv=[tool,config,work]
        for row in pins["local"]:
            source=args.archives/("orange-desktop-macos-arm64-"+row["archive"][:16]+".tar.gz")
            assert not source.is_symlink() and source.stat().st_size==row["size"]
            data=source.read_bytes()
            assert hashlib.sha256(data).hexdigest()==row["archive"]
            frozen=work/source.name
            frozen.write_bytes(data)
            folder=work/row["archive"]
            folder.mkdir(mode=0o700)
            with tarfile.open(frozen) as archive:
                archive.extractall(folder,filter="data")
            argv.extend([frozen,folder/"orange_desktop.app"])
        subprocess.run(argv,check=True,timeout=100)
        if args.app:
            app=args.app.resolve(strict=True)
            actual=json.loads(subprocess.check_output([tool,"current",app],timeout=60))
            assert actual["state"]=="current" and actual["channel"]=="unconfigured"
            assert actual["signature"]=="local" and actual["platform"]=="macos-arm64"
            assert actual==json.loads(subprocess.check_output([app/"Contents/MacOS/orange_desktop","--verify-update"],timeout=60))
            print(json.dumps(actual,sort_keys=True))


if __name__=="__main__":
    main()
