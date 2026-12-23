#!/usr/bin/env python3.12
"""Refresh desktop pins only from a reviewed, committed workspace. No sibling repository required."""
import argparse
import json
from pathlib import Path
import re
import sys
import tempfile
import tomllib

from export_shared_workspace import ROOT, DESKTOP, git, extract, inputs, project, digest

sys.path.insert(0, str(ROOT / DESKTOP / "scripts"))
from shared_inputs import SDK, inventory, verify_file


def render(rev):
    if not re.fullmatch("[a-f0-9]{40}", rev):
        raise ValueError("An immutable full revision is required")
    with tempfile.TemporaryDirectory() as scratch:
        path = Path(scratch).resolve()
        tree, desktop = path / "workspace", path / "ui"
        cargo = {}
        for folder, scope in [(tree, "personal"), (desktop, "desktop")]:
            extract(folder, rev, inputs(scope))
            info = project(folder, scope)
            cargo[scope] = {"Cargo.toml": info["manifest"], "Cargo.lock": info["lock"]}
        package = tomllib.loads((tree / "Cargo.toml").read_text())["workspace"]["package"]
        runtime = tomllib.loads((tree / "core/agent-runtime/Cargo.toml").read_text())["package"]
        if runtime["version"] != {"workspace": True}:
            raise ValueError("Runtime version is no longer inherited")
        core = inventory(tree, ["core"])
        assets = {"server/config/local-model.lock.json"}
        for file in (tree / "core").rglob("*.rs"):
            for rel in re.findall(r'include_(?:str|bytes)!\(\s*"([^"]+)"', file.read_text()):
                src = (file.parent / rel).resolve().relative_to(tree).as_posix()
                if src.startswith("server/"):
                    assets.add(src)
        assets.update(["server/contracts/proto/worker.proto", "server/contracts/proto/host.proto"])
        resources = {key: digest(tree / key) for key in sorted(assets)}
        network = inventory(tree, SDK)
        for rel, value in {**resources, **core, **network, **cargo["personal"]}.items():
            verify_file(ROOT, rel, value)
        wire = "contracts/personal-node/network_v1.rs"
        target = "crates/desktop-bridge/src/host/owned_node/network_wire.rs"
        sha = digest(tree / "server" / wire)
        verify_file(ROOT / DESKTOP, target, sha)
        enrollment = dict(producer_commit=rev, source=wire, snapshot=target, sha256=sha)
        return {
            "runtime": dict(schema="orange-workspace-runtime-v1", origin_commit=rev,
                            version=package["version"], core=core, assets=resources, cargo=cargo),
            "orange-network": dict(producer_commit=rev, producer_repository="orange-agent",
                                   sha256=network, enrollment=enrollment),
        }


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--revision", required=True)
    cli.add_argument("--write", action="store_true")
    args = cli.parse_args()
    git("merge-base", "--is-ancestor", args.revision, "HEAD")
    pins = render(args.revision)
    directory = ROOT / DESKTOP / "config"
    # Advance a consumer binding only if the contract remains byte-identical
    # in both the selected commit and the checked-out desktop snapshot.
    for api in ("cancel", "directory", "media", "order", "result", "stream"):
        name = f"personal-{api}-api"
        pin = json.loads((directory / (name + ".lock.json")).read_bytes())
        verify_file(ROOT / DESKTOP, pin["snapshot"], pin["sha256"])
        verify_file(ROOT, pin["source"], pin["sha256"])
        producer = git("rev-parse", args.revision + ":" + pin["source"])
        snapshot = git("hash-object", str(ROOT / DESKTOP / pin["snapshot"]))
        if producer != snapshot:
            raise ValueError("Review changed contract before advancing " + name)
        pin.update(producer_commit=args.revision, runtime_commit=args.revision)
        pins[name] = pin
    for name, pin in pins.items():
        lock = directory / (name + ".lock.json")
        data = json.dumps(pin, indent=2, sort_keys=name in ("runtime", "orange-network")) + "\n"
        if args.write:
            lock.write_text(data)
        elif lock.read_text() != data:
            raise ValueError("Stale " + name + " pin")
    print("PASS workspace pins", args.revision)


if __name__ == "__main__":
    main()
