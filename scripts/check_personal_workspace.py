#!/usr/bin/env python3.12
"""Read-only audit of the import, pinned contracts and personal source archives."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import runpy
import tarfile
import tempfile

TOP = Path(__file__).resolve().parents[1]
IMPORT = "9e69996f9d7f593c271df7f5b1511e2318fc7641"
SOURCES = {
    "server": "6ec2500fead4d2abdfdccc77b975795005f98542",
    "apps/desktop": "0320cf138a1ececd3c20b07fb951c88087d8e9fa",
    "apps/web": "21b9bec27bafb8cfdd4bb67abd07c5d295102a1b",
    "apps/admin": "788bba8ca141b93ac6de7924952a16a1e80348de",
}


def git(*args, cwd=TOP):
    return subprocess.check_output(["git", *args], cwd=cwd, text=True).strip()


def check(ok, message):
    if not ok:
        raise ValueError(message)


def verify_import():
    git("merge-base", "--is-ancestor", IMPORT, "HEAD")
    check(git("show", "-s", "--format=%P", IMPORT).split() == list(SOURCES.values()),
          "The import must retain all four source histories")
    for path, source in SOURCES.items():
        tree = git("rev-parse", source + "^{tree}")
        check(git("rev-parse", IMPORT + ":" + path) == tree, f"Import mismatch: {path}")
        if path in ("apps/web", "apps/admin"):
            check(git("rev-parse", "HEAD:" + path) == tree, f"Paused tree changed: {path}")
        print("source", path, source, tree)


def verify_archive(path, head):
    # Check exact blob bytes, paths and executable bits under the same cwd
    # as the packaging scripts. Do not extract, build or run other clients.
    cwd = TOP
    layout = runpy.run_path(str(TOP / "scripts/export_shared_workspace.py"))
    paths = layout["inputs"](path)
    inventory = {}
    for entry in git("ls-files", "--stage", "-z", "--", *paths, cwd=cwd).split("\0"):
        if entry:
            fields, name = entry.split("\t", 1)
            mode, oid, index = fields.split()
            check(index == "0" and mode in {"100644", "100755"}, name)
            inventory[name] = (oid, mode == "100755")
    count = len(inventory)
    check("Cargo.lock" in inventory and "Cargo.toml" in inventory, path)
    with tempfile.TemporaryFile() as stream:
        subprocess.run(["git", "archive", head, "--", *paths], cwd=cwd, stdout=stream, check=True)
        stream.seek(0)
        with tarfile.open(fileobj=stream, mode="r|") as tar:
            for item in tar:
                if item.isdir():
                    continue
                check(item.isfile() and item.name in inventory, f"Unexpected entry: {item.name}")
                body = tar.extractfile(item).read()
                oid = hashlib.sha1(b"blob %d\0" % len(body) + body).hexdigest()
                check(inventory.pop(item.name) == (oid, bool(item.mode & 0o111)), item.name)
    check(not inventory, f"Missing {len(inventory)} files from {path}")
    with tempfile.TemporaryDirectory() as tmp:
        dest = Path(tmp) / "source"
        report = layout["export"](dest, head, path)
        check(not any((dest / name).exists() for name in ("apps/web","apps/admin","apps/desktop/vendor")), "Unexpected client input")
        print("archive", path, count, "files", report["members"], "crates", report["dependencies"], "locked")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--originals", action="store_true",
                        help="Check locally archived main refs and the rollback revisions without old checkouts")
    args = parser.parse_args()
    head = git("rev-parse", "HEAD")
    verify_import()
    check(not git("status", "--porcelain", "--", "server","core","network","services","apps/desktop",
                  "Cargo.toml","Cargo.lock","rust-toolchain.toml","scripts/export_shared_workspace.py"),
          "Uncommitted workspace input")
    for path in ("server", "desktop", "node"):
        verify_archive(path, head)
    if args.originals:
        for path, commit in SOURCES.items():
            role = path.split("/")[-1]
            original = git("rev-parse", f"refs/legacy/{role}/heads/main")
            git("merge-base", "--is-ancestor", original, commit)
            check(git("rev-parse", commit + "^{tree}") == git("rev-parse", IMPORT + ":" + path),
                  "Missing original tree: " + role)
        print("original local main refs and imported rollback revisions retained")
    desktop = TOP / "apps/desktop"
    for command in (["scripts/network-source.py", "--server", TOP / "server"],
                    ["scripts/import-runtime.py", "--verify"], ["scripts/check-bridge-surface.py"]):
        subprocess.run([sys.executable, "-B", *command], cwd=desktop, check=True)
    lock = json.loads((desktop / "config/orange-network.lock.json").read_bytes())["enrollment"]
    check((TOP / "server" / lock["source"]).read_bytes() == (desktop / lock["snapshot"]).read_bytes(),
          "Desktop and node enrollment contracts differ")
    check(git("rev-parse", "HEAD") == head, "HEAD changed during the audit")
    print("PASS personal workspace", head)


if __name__ == "__main__":
    main()
