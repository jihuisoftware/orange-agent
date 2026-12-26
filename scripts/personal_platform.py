"""Pair a reproducible local service archive to the exact desktop Worker identity."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RELEASES = ROOT / ".local/releases"
LOCK = ROOT / "apps/desktop/config/personal-worker.lock.json"
PROGRAMS = {"orange-user-api", "orange-worker", "orange-worker-gateway",
            "network-coordinator", "network-relay", "orange-personal-node"}


def checked(ok, detail):
    if not ok:
        raise ValueError(detail)


def sha(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def identity(path):
    subprocess.run(["codesign", "--verify", "--strict", path], check=True)
    info = subprocess.check_output(["codesign", "-dvvv", path], stderr=subprocess.STDOUT, text=True)
    cdhash, = re.findall(r"^CDHash=([0-9a-f]{40})$", info, re.M)
    return cdhash


def check_source(revision):
    checked(re.fullmatch("[a-f0-9]{40}", revision), "Expected a full service revision")
    subprocess.run(["git","merge-base","--is-ancestor",revision,"HEAD"], cwd=ROOT, check=True)
    # The desktop binding itself must follow the service commit.
    paths = ["server","network","core","services","Cargo.toml","Cargo.lock","scripts/export_shared_workspace.py",
             "apps/desktop/scripts/rust_release_paths.py"]
    subprocess.run(["git","diff","--quiet",revision,"--",*paths], cwd=ROOT, check=True)


def inspect_archive(path, digest, revision):
    checked(not path.is_symlink() and path.is_file(), "Missing regular service archive")
    with path.open("rb") as src:
        checked(hashlib.file_digest(src,"sha256").hexdigest()==digest, "Service archive digest mismatch")
        src.seek(0)
        with tarfile.open(fileobj=src, mode="r:gz") as tar:
            hashes = {}
            binaries = {}
            manifest = None
            total = 0
            for item in tar:
                name = item.name.removeprefix("orange-platform/")
                total += item.size
                checked(item.isfile() and item.name.startswith("orange-platform/") and
                        item.size<=256*1024*1024 and total<=512*1024*1024 and
                        name not in hashes and not {"","..","."}.intersection(name.split("/")),
                        "Unexpected service archive member")
                with tar.extractfile(item) as f:
                    if name=="manifest.json":
                        checked(manifest is None and item.size<=1024*1024,"Duplicate or oversized service manifest")
                        manifest = json.load(f)
                        continue
                    hashes[name] = hashlib.file_digest(f,"sha256").hexdigest()
                if name.startswith("bin/"):
                    binaries[name[4:]] = hashes[name]
            checked(manifest and manifest["profile"]=="personal-macos-arm64-v1" and
                    manifest["native_source"]==revision and manifest["sha256"]==hashes and
                    manifest["schema_version"]==153 and set(binaries)==PROGRAMS,
                    "Platform inventory mismatch")
            with tempfile.TemporaryDirectory() as tmp:
                worker=Path(tmp)/"orange-worker"
                with tar.extractfile("orange-platform/bin/orange-worker") as f:
                    worker.write_bytes(f.read())
                worker.chmod(0o700)
                pin=dict(schema="orange-personal-worker-v1",target="aarch64-apple-darwin",
                         revision=revision,archive_sha256=digest,bytes=worker.stat().st_size,
                         sha256=binaries["orange-worker"],cdhash=identity(worker))
    return pin,binaries


def bind(report_path):
    report=json.loads(report_path.read_text().splitlines()[-1])
    revision=report["native_source"]
    check_source(revision)
    folder=ROOT/"server/.local/personal-release"/revision
    native=json.loads((folder/"native-build.json").read_bytes())
    digest=report["sha256"]
    name=f"orange-personal-macos-arm64-{digest[:16]}.tar.gz"
    checked(re.fullmatch("[a-f0-9]{64}",digest) and report["archive"]==name and
            report["identical_archives"]==2 and report["tampered_copy_refused"] and report["missing"]==0 and
            native["profile"]=="personal" and native["source_commit"]==revision and
            native["target"]=="aarch64-apple-darwin" and native["reproducible"],
            "Incomplete service reproduction")
    archive=folder/name
    pin,binaries=inspect_archive(archive,digest,revision)
    checked(native["builds"]==[binaries,binaries],"Service binary drift")
    RELEASES.mkdir(parents=True,exist_ok=True)
    dest=RELEASES/name
    if not dest.exists():
        with tempfile.NamedTemporaryFile(dir=RELEASES) as temp:
            temp.write(archive.read_bytes())
            temp.flush()
            checked(sha(Path(temp.name))==digest,"Source archive changed")
            os.link(temp.name,dest)
    checked(not dest.is_symlink() and sha(dest)==digest,"Conflicting service archive")
    with tempfile.NamedTemporaryFile(dir=LOCK.parent,delete=False) as f:
        f.write((json.dumps(pin,indent=2)+"\n").encode())
    os.replace(f.name,LOCK)
    print("Verified paired service",name)


def paired():
    pin=json.loads(LOCK.read_bytes())
    check_source(pin["revision"])
    digest=pin["archive_sha256"]
    checked(re.fullmatch("[a-f0-9]{64}",digest),"Invalid service pin")
    archive=RELEASES/f"orange-personal-macos-arm64-{digest[:16]}.tar.gz"
    confirmed,programs=inspect_archive(archive,digest,pin["revision"])
    checked(pin==confirmed,"Worker differs from pinned archive")
    return archive,dict(archive=archive.name,sha256=digest,revision=pin["revision"],
                        binaries=programs,schema_version=153)
