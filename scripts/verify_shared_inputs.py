#!/usr/bin/env python3.12
"""Exercise the actual offline Desktop verifier on disposable component exports."""
from pathlib import Path
import json
import subprocess
import sys
import tempfile

from export_shared_workspace import export, git, require


def main():
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve() / "source"
        export(root, git("rev-parse", "HEAD"), "desktop")
        desktop = root / "apps/desktop"
        command = [sys.executable, "-B", desktop / "scripts/import-runtime.py", "--verify"]

        def rejected(message):
            result = subprocess.run(command, text=True, capture_output=True)
            require(result.returncode != 0 and message in result.stderr, "Expected " + message)

        for name, reason in [
            ("core/agent-runtime/src/lib.rs", "Unreviewed shared core"),
            ("network/orange-network/src/lib.rs", "Network SDK source changed"),
            ("Cargo.lock", "Unexpected workspace manifest"),
            ("server/config/local-model.lock.json", "Changed or missing pinned file"),
            ("server/contracts/personal-node/network_v1.rs", "Changed or missing pinned file"),
        ]:
            target = root / name
            raw = target.read_bytes()
            target.write_bytes(raw + b" ")
            rejected(reason)
            target.write_bytes(raw)
        src = root / "core/domain/src/lib.rs"
        saved = root / "saved.rs"
        src.rename(saved)
        rejected("Unreviewed shared core")
        src.symlink_to(saved)
        rejected("Linked source")
        saved.replace(src)
        vendor = desktop / "vendor"
        vendor.mkdir()
        rejected("Unexpected legacy source")
        vendor.rmdir()
        lock = desktop / "config/runtime.lock.json"
        raw = lock.read_bytes()
        pin = json.loads(raw)
        del pin["version"]
        lock.write_text(json.dumps(pin))
        rejected("Invalid Runtime pin")
        lock.write_bytes(raw)
        subprocess.run(command, check=True)
        print("PASS isolated tamper, removal, link, missing runtime version and restored inputs")


if __name__ == "__main__":
    main()
