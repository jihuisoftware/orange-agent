#!/usr/bin/env python3
"""Flutter Native Assets hook installed only in a G3 source export."""
import hashlib
import json
from pathlib import Path
import re
import sys


def verify(desktop):
    root = desktop.parents[1]
    lock = desktop / "config/runtime.lock.json"
    if lock.is_symlink() or not lock.is_file() or lock.resolve() != lock:
        raise ValueError("Expected a regular workspace pin")
    pin = json.loads(lock.read_bytes())
    if (pin.get("schema") != "orange-workspace-runtime-v1"
            or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", pin.get("version", ""))
            or not re.fullmatch("[a-f0-9]{40}", pin["origin_commit"])):
        raise ValueError("Expected an exported runtime")
    # Old stand-alone model bundles belong to a different runtime revision.
    for name in (".local/model-bundle", "vendor"):
        path = desktop / name
        if path.exists() or path.is_symlink():
            raise ValueError("Offline development export does not allow " + name)
    expected = pin["files"]
    mandatory = {"Cargo.lock", "Cargo.toml", "config/local-model.lock.json",
                 "core/agent-runtime/Cargo.toml", "network/orange-network/Cargo.toml",
                 "apps/desktop/crates/desktop-bridge/build.rs"}
    if not mandatory.issubset(expected):
        raise ValueError("Incomplete workspace input pin")
    seen = set()
    for name in ("Cargo.lock", "Cargo.toml", "core", "network", "services", "config",
                 "contracts", "scripts", "backends", "apps/desktop/crates/desktop-bridge"):
        base = root / name
        if base.is_symlink() or base.resolve() != base:
            raise ValueError("Linked workspace root: " + name)
        for path in ([base] if base.is_file() else base.rglob("*")):
            rel = path.relative_to(root).as_posix()
            if path.is_symlink():
                raise ValueError("Linked workspace input: " + rel)
            if path.is_dir():
                continue
            if not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != expected.get(rel):
                raise ValueError("Changed workspace input: " + rel)
            seen.add(rel)
    if seen != set(expected):
        raise ValueError("Missing workspace input")
    print("PASS shared workspace inputs", pin["origin_commit"], len(seen))


if __name__ == "__main__":
    if sys.argv[1:] != ["--verify"]:
        raise SystemExit("Only --verify is supported in exported builds")
    verify(Path(__file__).resolve().parents[1])
