#!/usr/bin/env python3
"""Exercise local development archive activation and interrupted upgrade recovery.
No user-writable update feed or unpinned executable is accepted here.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import subprocess
import tarfile
import tempfile

from environment import ROOT

# These are the SHA-256s of two independently rebuilt arm64 development packages.
# This rehearsal has no authority to sign, distribute or install public updates.
PREVIOUS = "58fd7028a67501867fb5e33984cfaea513715e47d1bb52a4cc885e39ab06ef0e"
NEXT = "b377cea82ea04abaa6229b10bfca49015eb64968c0428d45e9a3ff6029d0ae2b"
PINS = (PREVIOUS, NEXT)
APP = "orange_desktop.app"
inspect = runpy.run_path(str(ROOT / "scripts/package-desktop-release.py"))["inspect"]


def stage(archive, expected, root):
    if expected not in PINS:
        raise ValueError("Unknown development archive")
    dest = root / expected
    with archive.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != expected:
            raise ValueError("Archive digest mismatch")
        stream.seek(0)
        dest.mkdir(mode=0o700)
        with tarfile.open(fileobj=stream, mode="r:gz") as bundle:
            bundle.extractall(dest, filter="data")
    return dest / APP


def probe(root, release):
    if release not in PINS:
        raise ValueError("Unknown slot")
    app = root / release / APP
    if app.resolve(strict=True) != app:
        raise ValueError("Slot may not be redirected")
    # The existing package verifier checks codesign, entitlements, ABI, model
    # component inventory and platform before its read-only installation probe.
    details = inspect(app)
    if details["app_bundle_id"] != "dev.orangeagent.orangeDesktop" or not details["sandboxed"]:
        raise ValueError("Unexpected installation identity")
    return details


def read_state(root):
    data = json.loads((root / "slots.json").read_bytes())
    if set(data) != {"current", "fallback", "pending"} or data["current"] not in PINS:
        raise ValueError("Invalid local activation journal")
    if type(data["pending"]) is not bool or data["fallback"] not in PINS:
        raise ValueError("Invalid local fallback")
    if data["pending"] and data["current"] == data["fallback"]:
        raise ValueError("Cannot recover a pending slot from itself")
    return data


def store(root, current, fallback, pending):
    with tempfile.NamedTemporaryFile(mode="w", dir=root, delete=False) as out:
        json.dump(dict(current=current, fallback=fallback, pending=pending), out)
        out.flush()
        os.fsync(out.fileno())
    os.replace(out.name, root / "slots.json")
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def recover(root):
    state = read_state(root)
    chosen = state["fallback"] if state["pending"] else state["current"]
    probe(root, chosen)
    if state["pending"]:
        store(root, chosen, chosen, False)
    return chosen


def prepare(root, candidate):
    previous = recover(root)
    if previous == candidate:
        raise ValueError("Already active")
    probe(root, candidate)
    store(root, candidate, previous, True)


def commit(root):
    state = read_state(root)
    if not state["pending"]:
        raise ValueError("No pending version")
    probe(root, state["current"])
    store(root, state["current"], state["fallback"], False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("previous", type=Path)
    parser.add_argument("candidate", type=Path)
    args = parser.parse_args()
    if not __debug__:
        raise RuntimeError("Assertions required")
    with tempfile.TemporaryDirectory(prefix="orange-upgrade-") as temp:
        root = Path(temp).resolve()
        old = stage(args.previous, PREVIOUS, root)
        assert old.is_dir()
        before = probe(root, PREVIOUS)
        store(root, PREVIOUS, PREVIOUS, False)
        try:
            stage(args.previous, NEXT, root)
        except ValueError as exc:
            assert str(exc) == "Archive digest mismatch" and not (root / NEXT).exists()
        else:
            raise AssertionError("Accepted wrong archive")
        app = stage(args.candidate, NEXT, root)
        prepare(root, NEXT)
        assert read_state(root)["pending"]
        # Restart an independent interpreter between activation and confirmation.
        result = subprocess.check_output([
            os.sys.executable, "-B", "-c",
            "import runpy,sys,pathlib; print(runpy.run_path(sys.argv[1])['recover'](pathlib.Path(sys.argv[2])))",
            str(Path(__file__).resolve()), str(root)
        ], cwd=ROOT / "scripts", text=True)
        assert result.strip() == PREVIOUS and recover(root) == PREVIOUS
        prepare(root, NEXT)
        commit(root)
        assert recover(root) == NEXT
        after = probe(root, NEXT)
        prepare(root, PREVIOUS)
        commit(root)
        assert recover(root) == PREVIOUS
        prepare(root, NEXT)
        # Damage a sealed resource in the scratch copy only, after the first
        # verification and before the second. The signed archive stays intact.
        resource = app / "Contents/Resources/orange-model-embed.json"
        assert resource.resolve() == resource and resource.is_file()
        with resource.open("ab") as out:
            out.write(b" ")
        try:
            commit(root)
        except subprocess.CalledProcessError as exc:
            assert exc.cmd[0] == "codesign" and exc.returncode != 0
        else:
            raise AssertionError("Corrupt slot activated")
        assert recover(root) == PREVIOUS and read_state(root)["pending"] is False
        print(json.dumps(dict(previous=PREVIOUS, candidate=NEXT, upgrade=True, rollback=True,
                              restart_before_confirmation=True, bad_digest_rejected=True,
                              modified_signature_rejected=True, fallback_verified=True,
                              runtime=[before["runtime_commit"], after["runtime_commit"]],
                              system_install=False, public_signing=False)))


if __name__ == "__main__":
    main()
