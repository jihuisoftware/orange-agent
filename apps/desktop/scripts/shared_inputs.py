"""Verify the same Rust sources in the checkout and in a standalone desktop export."""
import hashlib
import json
from pathlib import Path
import re
import subprocess

DESKTOP = Path(__file__).resolve().parents[1]
ROOT = DESKTOP.parents[1]
SDK = ("network/orange-network", "network/orange-network-protocol")


def require(test, reason):
    if not test:
        raise ValueError(reason)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inventory(root, bases):
    result = {}
    for name in bases:
        parent = root / name
        require(parent.is_dir() and parent.resolve() == parent, "Missing or linked " + name)
        for file in sorted(parent.rglob("*")):
            rel = file.relative_to(root).as_posix()
            require(not file.is_symlink(), "Linked source: " + rel)
            if file.is_dir():
                continue
            require(file.is_file(), "Unexpected source type: " + rel)
            result[rel] = sha(file)
    return result


def verify_file(root, name, expected):
    target = root / name
    require(not Path(name).is_absolute() and ".." not in Path(name).parts and
            target.resolve() == target and target.is_file() and sha(target) == expected,
            "Changed or missing pinned file: " + name)


def verify_network(repo=None):
    lock = json.loads((DESKTOP / "config/orange-network.lock.json").read_bytes())
    rev = lock["producer_commit"]
    require(lock["producer_repository"] == "orange-agent" and re.fullmatch("[0-9a-f]{40}", rev),
            "Unpinned network source")
    require(inventory(ROOT, SDK) == lock["sha256"], "Network SDK source changed")
    pin = lock["enrollment"]
    require(pin["source"] == "contracts/personal-node/network_v1.rs" and
            pin["snapshot"] == "crates/desktop-bridge/src/host/owned_node/network_wire.rs",
            "Unrecognized network enrollment")
    verify_file(ROOT / "server", pin["source"], pin["sha256"])
    verify_file(DESKTOP, pin["snapshot"], pin["sha256"])
    if repo is not None:
        for rel, expected in {**lock["sha256"], "server/" + pin["source"]: pin["sha256"]}.items():
            raw = subprocess.check_output(["git", "show", rev + ":" + rel], cwd=repo)
            require(hashlib.sha256(raw).hexdigest() == expected, "Producer mismatch: " + rel)
    return rev


def verify():
    vendor = DESKTOP / "vendor"
    require(not vendor.exists() and not vendor.is_symlink(), "Unexpected legacy source directory")
    lock = json.loads((DESKTOP / "config/runtime.lock.json").read_bytes())
    require(lock["schema"] == "orange-workspace-runtime-v1" and
            re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", lock.get("version", "")) and
            re.fullmatch("[0-9a-f]{40}", lock.get("origin_commit", "")), "Invalid Runtime pin")
    require(inventory(ROOT, ["core"]) == lock["core"], "Unreviewed shared core changes")
    require("server/config/local-model.lock.json" in lock["assets"], "No model catalog")
    for name, expected in lock["assets"].items():
        verify_file(ROOT, name, expected)
    pair = {name: sha(ROOT / name) for name in ("Cargo.toml", "Cargo.lock")}
    require(pair in lock["cargo"].values(), "Unexpected workspace manifest or dependency lock")
    for name in pair:
        verify_file(ROOT, name, pair[name])
    require(verify_network() == lock["origin_commit"], "Mixed Runtime and network revisions")
    return lock
