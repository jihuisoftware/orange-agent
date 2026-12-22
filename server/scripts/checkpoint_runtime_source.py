"""Verify and extract the committed shared-runtime archive using its open descriptor."""
import hashlib
import json
from pathlib import Path,PurePosixPath
import subprocess
import tarfile

def unpack_runtime(archive,expected,source,repo):
    with archive.open("rb") as stream:
        if hashlib.file_digest(stream,"sha256").hexdigest()!=expected:raise ValueError("Shared-runtime archive digest mismatch")
        stream.seek(0)
        with tarfile.open(fileobj=stream,mode="r:gz") as tar:
            members=tar.getmembers()
            names={m.name for m in members}
            if len(names)!=len(members) or any(not m.isreg() or m.name!=str(PurePosixPath(m.name)) or PurePosixPath(m.name).is_absolute()
                    or ".." in PurePosixPath(m.name).parts for m in members):raise ValueError("Unexpected source member")
            manifest=json.load(tar.extractfile("release-manifest.json"))
            commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=repo,text=True).strip()
            if manifest["schema"]!="orange-shared-runtime-source-v1" or manifest["origin_repository"]!="orange-agent-server" or manifest["origin_commit"]!=commit:
                raise ValueError("Different source revision")
            if names!=set(manifest["content_sha256"])|{"release-manifest.json"}:raise ValueError("Incomplete extracted inventory")
            source.mkdir(parents=True)
            tar.extractall(source,filter="data")
    for name,digest in manifest["content_sha256"].items():
        with (source/name).open("rb") as f:
            if hashlib.file_digest(f,"sha256").hexdigest()!=digest:raise ValueError("Invalid runtime source: "+name)
    return source
