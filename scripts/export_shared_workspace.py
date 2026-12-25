#!/usr/bin/env python3.12
"""Export only committed personal build inputs. Projected locks must be subsets of the root lock."""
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
DESKTOP = "apps/desktop"
BRIDGE = DESKTOP + "/crates/desktop-bridge"
CORE = ["core/" + x for x in ("domain", "protocol", "platform-files", "model-runtime", "agent-runtime")]
SDK = ["network/orange-network-protocol", "network/orange-network"]
SERVER = ["services/control-plane", "services/worker", "network/network-coordinator", "network/network-relay"]
ADAPTER = "core/agent-adapter"
HOST = "core/agent-host"
DAEMON = "services/orange-agentd"
MEMBERS = {
    "personal": CORE + SDK + SERVER + [BRIDGE, ADAPTER, HOST, DAEMON],
    "server": CORE + SDK + SERVER,
    "node": CORE[:-1] + SDK + ["services/worker"],
    "desktop": CORE + SDK + [BRIDGE, ADAPTER, HOST, DAEMON],
}
CLOUD = ["server/scripts/" + name for name in ("cloud-workspace-driver.py", "cloud_tools.py",
          "cloud/qualify_guest.py", "cloud/workspace_payload.rs")]
NODE_TOOLS = ["server/distribution/personal/" + name for name in
              ("linux-node.py", "switch-node.py", "nearby-pair.py", "dev-host.py")]
UI_TOOLS = ["shared_inputs.py", "import-runtime.py", "network-source.py", "model-bundle-fingerprint.py", "model_bundle.py"]
ROOT_INPUTS = ["Cargo.toml", "Cargo.lock", "rust-toolchain.toml"]
SHARED = ["server/contracts/proto", "server/contracts/json-schema", "server/contracts/fixtures",
          "server/contracts/registry", "server/contracts/personal-node",
          "server/config/local-*.json", "server/config/journal-schema.json", "server/config/transcription-probe.v1.json",
          "server/config/worker-isolation-release.v1.json", "server/backends/orange_inference_backends/*.py"]


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT).decode().strip()


def inputs(scope, linux=False):
    paths = ROOT_INPUTS + MEMBERS[scope] + SHARED
    if scope in ("server", "personal"):
        paths += ["server/config", "server/contracts", "server/docs"] + CLOUD
    if scope == "node":
        paths.remove("services/worker")
        paths += ["services/worker/src", "services/worker/Cargo.toml"] + NODE_TOOLS
    if BRIDGE in paths:
        parts = ["config", "contracts"]
        if linux:
            parts += ["scripts/" + x for x in UI_TOOLS]
            parts += ["apps/desktop/" + x for x in ("lib", "assets", "hook", "linux", "pubspec.yaml", "pubspec.lock")]
        else:
            parts += ["apps/desktop", "scripts", "distribution/project-runner", "examples"]
        paths += [DESKTOP + "/" + x for x in parts]
    return paths


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def registry(lock):
    return {(p["name"], p["version"], p["source"], p["checksum"])
            for p in tomllib.loads(lock.read_text())["package"] if "source" in p}


def project(stage, scope):
    manifest, lock = stage / "Cargo.toml", stage / "Cargo.lock"
    source = manifest.read_text()
    ws = tomllib.loads(source)["workspace"]
    require(set(ws["members"]) == set(MEMBERS["personal"]), "Review changed workspace members")
    allowed = registry(lock)
    if scope != "personal":
        members = [p for p in ws["members"] if p in MEMBERS[scope]]
        source = re.sub(r"^members = .*$", "members = " + json.dumps(members), source, count=1, flags=re.M)
        manifest.write_text(source)
    channel = "1.98.1" if scope == "desktop" else "1.97.1"

    def metadata(*extra):
        return json.loads(subprocess.check_output(
            ["rustup", "run", channel, "cargo", "metadata", "--offline", "--format-version", "1", *extra],
            cwd=stage, env=dict(os.environ, CARGO_NET_OFFLINE="true")))

    if scope != "personal":
        metadata()
    data = metadata("--locked")
    local = [p for p in data["packages"] if p["source"] is None]
    require({str(Path(p["manifest_path"]).parent.relative_to(stage)) for p in local} == set(MEMBERS[scope]),
            "Unexpected local dependency")
    require(len({p["name"] for p in local}) == len(data["workspace_members"]) == len(local),
            "Missing or duplicate package")
    actual = registry(lock)
    require(actual <= allowed, "New dependency outside the reviewed workspace lock")
    return dict(members=len(local), dependencies=len(actual), lock=digest(lock), manifest=digest(manifest))


def extract(stage, rev, paths):
    require(re.fullmatch("[a-f0-9]{40}", rev), "Full commit required")
    with tempfile.TemporaryFile() as stream:
        subprocess.run(["git", "archive", rev, "--", *paths], cwd=ROOT, stdout=stream, check=True)
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r|") as archive:
            for entry in archive:
                if entry.isdir():
                    continue
                name = Path(entry.name)
                require(entry.isfile() and not name.is_absolute() and
                        not {"..", ".git", ".local", ".env", "target", "vendor"}.intersection(name.parts)
                        and name.suffix not in {".gguf", ".key", ".pem", ".p12", ".sqlite"}, entry.name)
                path = stage / name
                path.parent.mkdir(parents=True, exist_ok=True)
                with path.open("xb") as out:
                    out.write(archive.extractfile(entry).read())
                if entry.mode & 0o111:
                    path.chmod(0o700)


def export(dest, rev, scope="personal", *, linux=False):
    dest = dest.parent.resolve(strict=True) / dest.name
    require(not dest.exists() and not dest.is_symlink(), "Refusing to replace existing output")
    with tempfile.TemporaryDirectory(dir=dest.parent) as scratch:
        stage = Path(scratch).resolve() / "source"
        extract(stage, rev, inputs(scope, linux))
        info = project(stage, scope)
        if scope in ("personal", "desktop"):
            desktop = stage / DESKTOP
            subprocess.run([sys.executable, "-B", desktop / "scripts/import-runtime.py", "--verify"],
                           cwd=desktop, check=True)
        stage.rename(dest)
    return dict(commit=rev, scope=scope, **info)


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("out", type=Path)
    cli.add_argument("--scope", choices=MEMBERS, default="personal")
    cli.add_argument("--commit", default="HEAD")
    args = cli.parse_args()
    dest = args.out.parent.resolve(strict=True) / args.out.name
    if dest.is_relative_to(ROOT):
        require(dest.is_relative_to(ROOT / "server/.local"), "Choose a scratch directory outside tracked paths")
    os.umask(0o077)
    print(json.dumps(export(dest, git("rev-parse", "--verify", "--end-of-options", args.commit+"^{commit}"), args.scope)))


if __name__ == "__main__":
    main()
