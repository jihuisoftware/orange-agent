#!/usr/bin/env python3.12
"""Stage the G3 Cargo layout from one commit without changing either shipping build."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
BRIDGE = Path("apps/desktop/crates/desktop-bridge")
LOCK_DIGEST = "a2e7361f5057f70625677c9bce2efa0597c2d3337581fc109e25f18b0cda7323"
INPUTS = [
    "server/Cargo.toml", "server/Cargo.lock", "server/crates", "server/services",
    "server/config", "server/contracts", "server/backends", "server/docs",
    "server/scripts/cloud-workspace-driver.py", "server/scripts/cloud_tools.py",
    "server/scripts/cloud/qualify_guest.py", "server/scripts/cloud/workspace_payload.rs",
    "apps/desktop/Cargo.toml", "apps/desktop/Cargo.lock", "apps/desktop/config",
    "apps/desktop/contracts", str(BRIDGE),
    "apps/desktop/apps/desktop", "apps/desktop/scripts/model_bundle.py",
    "apps/desktop/scripts/model-bundle-fingerprint.py", "apps/desktop/scripts/embed-model-service.py",
    "apps/desktop/scripts/desktop_update_policy.py", "scripts/verify_shared_inputs.py",
]


def require(ok, message):
    if not ok:
        raise ValueError(message)


def registry(path):
    return {(p["name"], p["version"], p["source"], p["checksum"])
            for p in tomllib.loads(path.read_text())["package"] if "source" in p}


def source(path):
    if path.startswith("server/"):
        path = path.removeprefix("server/")
        if path.startswith(("crates/orange-network", "services/network-")):
            return "network/" + path.split("/", 1)[1]
        if path.startswith("crates/"):
            return "core/" + path.removeprefix("crates/")
    return path


def staged_inputs(stage, rev):
    # Extract only regular, tracked build inputs. No local toolchains, secret
    # files, client vendor snapshots, Web or Admin sources go into the stage.
    with tempfile.TemporaryFile() as stream:
        subprocess.run(["git", "archive", rev, "--", *INPUTS], cwd=ROOT, stdout=stream, check=True)
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r|") as archive:
            for entry in archive:
                if entry.isdir():
                    continue
                path = stage / source(entry.name)
                require(entry.isfile() and path.resolve().is_relative_to(stage), entry.name)
                require(not {".git", ".local", ".env", "target", "vendor"}.intersection(path.parts),
                        entry.name)
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("xb") as out:
                    out.write(archive.extractfile(entry).read())
                if entry.mode & 0o111:
                    path.chmod(0o700)


def join_workspace(stage):
    desktop = stage / "apps/desktop"
    manifest = stage / "Cargo.toml"
    server = manifest.read_text()
    client = (desktop / "Cargo.toml").read_text()
    server_ws = tomllib.loads(server)["workspace"]
    client_ws = tomllib.loads(client)["workspace"]
    require(server_ws["package"] == client_ws["package"], "Different Rust workspace versions")
    require(client_ws["dependencies"]["flutter_rust_bridge"] == "=2.13.0", "Review FRB version")
    members = [str(BRIDGE)] + [source("server/" + m) for m in server_ws["members"]]
    server = re.sub(r"^members = .*$", "members = " + json.dumps(members), server, count=1, flags=re.M)
    server = server.replace('path = "crates/orange-network', 'path = "network/orange-network')
    server = server.replace('path = "crates/', 'path = "core/')
    server = server.replace("[workspace.dependencies]", '''[workspace.dependencies]
orange-agent-runtime = { path = "core/agent-runtime", version = "=0.1.0" }
flutter_rust_bridge = "=2.13.0"''')
    manifest.write_text(server)
    control = stage / "services/control-plane/Cargo.toml"
    control.write_text(control.read_text().replace("../../crates/agent-runtime", "../../core/agent-runtime"))
    # Keep the server forbid(unsafe_code) rule. Only FRB generated code needs
    # the desktop package's scoped exception.
    bridge = stage / BRIDGE / "Cargo.toml"
    lints = client[client.index("[workspace.lints.rust]"):].replace("[workspace.lints.", "[lints.")
    bridge.write_text(bridge.read_text().replace("[lints]\nworkspace = true", lints))
    build = stage / BRIDGE / "build.rs"
    require(hashlib.sha256(build.read_bytes()).hexdigest() ==
            "916c7b4544ea2b9ce158e2d4858d82bb4daee155a9caa82c6b1cd41e544acf7e",
            "Review the model-catalog build hook before changing its source path")
    text = build.read_text()
    start = text.index("    let lock =")
    end = text.index('    println!("cargo:rerun-if-changed={}", catalog.display());')
    build.write_text(text[:start] + '''    let catalog = root.join("../../config/local-model.lock.json").canonicalize().expect("model catalog");
''' + text[end:])
    allowed = registry(stage / "Cargo.lock") | registry(desktop / "Cargo.lock")
    for name in ("Cargo.toml", "Cargo.lock"):
        (desktop / name).unlink()
    return allowed


def verify(stage, allowed):
    def metadata(channel, *extra):
        return json.loads(subprocess.check_output(
            ["rustup", "run", channel, "cargo", "metadata", "--offline", "--format-version", "1", *extra],
            cwd=stage, env=dict(os.environ, CARGO_NET_OFFLINE="true")))

    metadata("1.97.1")
    lock = stage / "Cargo.lock"
    require(hashlib.sha256(lock.read_bytes()).hexdigest() == LOCK_DIGEST, "Unreviewed unified lock")
    actual = registry(lock)
    require(actual <= allowed, "Dependency absent from original locks")
    for channel in ("1.97.1", "1.98.1"):
        data = metadata(channel, "--locked")
        local = [p for p in data["packages"] if p["source"] is None]
        require(len(local) == len({p["name"] for p in local}) == 12, "Duplicate or missing member")
        require(set(data["workspace_members"]) == {p["id"] for p in local}, "External local crate")
        for package in local:
            path = Path(package["manifest_path"]).resolve().relative_to(stage)
            require(path.parts[0] in {"core", "network", "services"} or path == BRIDGE / "Cargo.toml",
                    f"Unexpected local package {path}")
    return len(actual)


def bind_flutter(stage, rev):
    desktop = stage / "apps/desktop"
    # The original host release pin refers to a different model supervisor.
    # Never attribute the new binary to that old release or embed its bundle.
    (stage / "scripts/verify_shared_inputs.py").rename(desktop / "scripts/import-runtime.py")
    sources = {}
    for name in ("Cargo.toml", "Cargo.lock", "core", "network", "services", "config",
                 "contracts", "scripts", "backends", str(BRIDGE)):
        path = stage / name
        for item in ([path] if path.is_file() else path.rglob("*")):
            if item.is_file():
                sources[item.relative_to(stage).as_posix()] = hashlib.sha256(item.read_bytes()).hexdigest()
    package = tomllib.loads((stage / "Cargo.toml").read_text())["workspace"]["package"]
    runtime = tomllib.loads((stage / "core/agent-runtime/Cargo.toml").read_text())["package"]
    require(runtime["version"] == {"workspace": True}, "Review independent Runtime version")
    receipt = dict(schema="orange-workspace-runtime-v1", version=package["version"],
                   origin_commit=rev, files=sources)
    (desktop / "config/runtime.lock.json").write_text(json.dumps(receipt, sort_keys=True) + "\n")
    subprocess.run([sys.executable, "-IB", desktop / "scripts/import-runtime.py", "--verify"],
                   cwd=desktop, check=True)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("out", type=Path, help="New, empty destination outside tracked sources")
    args = cli.parse_args()
    dest = args.out.parent.resolve(strict=True) / args.out.name
    if dest.is_relative_to(ROOT):
        require(dest.is_relative_to(ROOT / "server/.local"), "Choose a scratch directory outside tracked paths")
    require(not dest.exists() and not dest.is_symlink(), "Refusing to replace an existing directory")
    rev = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=dest.parent) as scratch:
        stage = Path(scratch).resolve() / "source"
        staged_inputs(stage, rev)
        count = verify(stage, join_workspace(stage))
        bind_flutter(stage, rev)
        stage.rename(dest)
    print(json.dumps(dict(commit=rev, members=12, dependencies=count, lock=LOCK_DIGEST)))


if __name__ == "__main__":
    main()
