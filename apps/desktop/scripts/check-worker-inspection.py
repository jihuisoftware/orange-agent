#!/usr/bin/env python3
"""Verify the pinned release file, negative cases and a short-lived process.
No configuration, credentials, GPU probes, network or model loads are used.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import os
import plistlib
import shutil
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "apps/desktop/macos/Runner/WorkerInspection.swift"
PIN = ROOT / "config/personal-worker.lock.json"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def extract(archive, work, pin):
    if digest(archive) != pin["archive_sha256"]:
        raise ValueError("Archive does not match the desktop lock")
    worker = work / "orange-worker"
    with tarfile.open(archive) as tar:
        member, = [m for m in tar if m.name == "orange-platform/bin/orange-worker"]
        if not member.isfile() or member.size != pin["bytes"] or not member.mode & 0o100:
            raise ValueError("Unexpected Worker member")
        with worker.open("xb") as dst, tar.extractfile(member) as src:
            shutil.copyfileobj(src, dst)
    if digest(worker) != pin["sha256"]:
        raise ValueError("Unverified Worker")
    worker.chmod(0o700)
    process = subprocess.run(["codesign", "-dvvv", worker], capture_output=True, text=True, check=True)
    found, = re.findall(r"^CDHash=([0-9a-f]{40})$", process.stderr, re.M)
    if found != pin["cdhash"]:
        raise ValueError("Process identity does not match the lock")
    return worker


def sandboxed(work, inspector, worker, pin):
    # A separate temporary app uses the real Release entitlements. Its test
    # binary is a resource of the test bundle, not a user file authorization.
    app = work / "Inspector.app"
    root = app / "Contents"
    for name in ("MacOS", "Helpers", "Resources"):
        (root / name).mkdir(parents=True)
    program = root / "MacOS/Inspector"
    shutil.copy2(inspector, program)
    test = root / "Helpers/orange-worker"
    shutil.copy2(worker, test)
    (root / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "dev.orangeagent.tests.workerInspection",
        "CFBundleExecutable": "Inspector", "CFBundlePackageType": "APPL",
        "CFBundleVersion": "1", "CFBundleShortVersionString": "1.0"}))
    (root / "Resources/orange-model-embed.json").write_text(json.dumps(
        {"schema": "orange-model-embed-v1", "personal_worker": pin}))
    entitlements = SOURCE.parent / "Release.entitlements"
    subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", entitlements, app], check=True)
    subprocess.run(["codesign", "--verify", "--strict", app], check=True)
    ent = subprocess.run(["codesign", "-d", "--entitlements", ":-", app], capture_output=True, check=True)
    actual = plistlib.loads(ent.stdout)
    assert actual == plistlib.loads(entitlements.read_bytes()) and actual["com.apple.security.app-sandbox"]
    assert digest(test) == pin["sha256"]
    with subprocess.Popen([test, "assess-gpu-group"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, cwd=work, env={}) as child:
        try:
            observation = json.loads(subprocess.check_output([program, str(child.pid)], timeout=15))
            assert child.poll() is None
            assert observation["state"] == "verified" and observation["revision"] == pin["revision"][:12]
            assert observation["process"] in ("matched", "unknown")
            print("Release sandbox test helper, pinned file verified, process observation:", observation["process"], flush=True)
            out, _ = child.communicate(timeout=8)
            assert child.returncode != 0 and out == b""
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=8)
    closed = json.loads(subprocess.check_output([program, str(child.pid)], timeout=15))
    assert closed["state"] == "verified" and closed["process"] == "unknown"
    print("PASS Release sandbox helper rejects a stopped process", flush=True)


def main():
    if not __debug__:
        raise RuntimeError("Assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument("--archive", type=Path, required=True)
    opts = parser.parse_args()
    pin = json.loads(PIN.read_bytes())
    with tempfile.TemporaryDirectory(prefix="orange-local-worker-") as temp:
        work = Path(temp).resolve()
        inspector = work / "inspect"
        subprocess.run(["xcrun", "swiftc", "-warnings-as-errors", "-O", SOURCE,
                        ROOT / "scripts/check-worker-inspection.swift", "-o", inspector], check=True)
        worker = extract(opts.archive, work, pin)
        expected = {"state": "verified", "process": "notRequested", "revision": pin["revision"][:12]}

        def inspect(path, pid="", marker=PIN):
            return json.loads(subprocess.check_output([inspector, marker, path, str(pid)], timeout=10))

        assert inspect(worker) == expected
        archive=work/('orange-personal-macos-arm64-'+pin['archive_sha256'][:16]+'.tar.gz')
        shutil.copyfile(opts.archive,archive)
        archive.chmod(0o600)
        assert inspect(archive,'--archive')==dict(state='archiveVerified',digest=pin['archive_sha256'],
                                                  revision=pin['revision'][:12])
        assert inspect(worker,'--archive')==dict(state='wrongFile')
        assert inspect(archive)==dict(state='wrongFile')
        with archive.open('r+b') as f:
            f.seek(-8,2)
            n=f.read(1)[0]
            f.seek(-8,2)
            f.write(bytes([n^1]))
        assert inspect(archive,'--archive')==dict(state='mismatch')
        archive.unlink()
        archive.symlink_to(opts.archive.resolve())
        assert inspect(archive,'--archive')==dict(state='unsafe')
        archive.unlink()
        archive.touch()
        assert inspect(archive,'--archive')==dict(state='mismatch')
        print('PASS service archive pin, wrong file, same-size tamper, symlink and empty file rejection',flush=True)
        fake = work / "bad.json"
        fake.write_text(json.dumps(dict(pin, cdhash="0" * 39)))
        assert inspect(worker, marker=fake) == {"state": "invalidPin"}
        for bad in ("0", "-1", "1", "02", " 3", "12.4", "2147483648"):
            assert subprocess.run([inspector, PIN, worker, bad], timeout=10).returncode == 3
        assert inspect(work / "orange-user-api") == {"state": "wrongFile"}
        other = work / "other"
        other.mkdir()
        sample = other / worker.name
        assert inspect(sample) == {"state": "unavailable"}
        sample.symlink_to(worker)
        assert inspect(sample) == {"state": "unsafe"}
        sample.unlink()
        sample.hardlink_to(worker)
        assert inspect(worker) == {"state": "unsafe"}
        sample.unlink()
        sample.mkdir()
        assert inspect(sample) == {"state": "unsafe"}
        sample.rmdir()
        os.mkfifo(sample)
        assert inspect(sample) == {"state": "unsafe"}
        sample.unlink()
        alias = work / "linked"
        alias.symlink_to(other, target_is_directory=True)
        shutil.copy2(worker, sample)
        assert inspect(alias / sample.name) == {"state": "unavailable"}
        sample.chmod(0o600)
        assert inspect(sample) == {"state": "notExecutable"}
        sample.chmod(0o722)
        assert inspect(sample) == {"state": "unsafe"}
        sample.chmod(0o700)
        with sample.open("r+b") as f:
            f.seek(pin["bytes"] - 7)
            byte = f.read(1)
            f.seek(-1, 1)
            f.write(bytes([byte[0] ^ 1]))
        assert inspect(sample) == {"state": "mismatch"}
        sample.write_bytes(b"#!/bin/sh\nexit 0\n")
        assert inspect(sample) == {"state": "mismatch"}
        shutil.copy2(worker, sample)
        assert inspect(sample) == expected
        assert inspect(worker, os.getpid()) == dict(expected, process="unknown")
        print("PASS pinned bytes, permissions, link and FIFO refusal, same-size tamper, malformed pin and PID rejection", flush=True)
        # The input-only command blocks on its empty pipe before parsing a
        # request. Close stdin without a request so no hardware is enumerated.
        assert digest(worker) == pin["sha256"]
        with subprocess.Popen([worker, "assess-gpu-group"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=work, env={}) as child:
            try:
                assert inspect(worker, child.pid) == dict(expected, process="matched")
                assert inspect(sample, child.pid) == dict(expected, process="unknown")
                assert child.poll() is None
                out, _ = child.communicate(timeout=8)
                assert child.returncode != 0 and out == b""
            finally:
                if child.poll() is None:
                    child.terminate()
                    child.wait(timeout=8)
        assert inspect(worker, child.pid) == dict(expected, process="unknown")
        assert digest(worker) == pin["sha256"]
        print("PASS process signing identity and same file required, different copy and exited PID unconfirmed", flush=True)
        sandboxed(work, inspector, worker, pin)


if __name__ == "__main__":
    main()
