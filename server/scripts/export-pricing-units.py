#!/usr/bin/env python3.12
"""Copy a committed pricing dictionary and cross-language examples to the Admin repository."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parents[1]
FILES = ("contracts/registry/pricing-units.v1.json", "contracts/fixtures/pricing-unit-examples.v1.json")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--admin-repo", type=Path, required=True)
    args = parser.parse_args()
    dest = args.admin_repo.resolve(strict=True)/"docs/contracts"
    if not dest.is_dir():
        raise ValueError("Missing Admin contract directory")
    source = subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    hashes = {}
    for path in FILES:
        blob = subprocess.check_output(["git","show",source+":"+path],cwd=ROOT)
        (dest/Path(path).name).write_bytes(blob)
        hashes[path] = hashlib.sha256(blob).hexdigest()
    (dest/"pricing-units.snapshot.json").write_text(json.dumps({"repository":"orange-agent-server","source":source,"sha256":hashes},indent=2)+"\n")


if __name__ == "__main__":
    main()
