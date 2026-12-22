"""Inventory the three SDK distributions and verify their pinned local release without extracting or installing code."""
import argparse
from email.parser import BytesParser
import hashlib
import io
import os
import stat
import json
from pathlib import Path, PurePosixPath
import re
import subprocess
import tarfile
import tomllib
import zipfile

SDK_NAMES={"rust":"orange-agent-sdk","typescript":"@orange-agent/sdk","python":"orange-agent-sdk"}
HASH=re.compile(r"[a-f0-9]{64}")
COMMIT=re.compile(r"[a-f0-9]{40}")
VERSION=re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)")

def sha(path):
    with path.open("rb") as stream:return hashlib.file_digest(stream,"sha256").hexdigest()

def filenames(version):
    if not isinstance(version,str) or not VERSION.fullmatch(version):raise ValueError("Invalid SDK release version")
    return dict(rust=f"orange-agent-sdk-{version}.crate",typescript=f"orange-agent-sdk-{version}.tgz",python=f"orange_agent_sdk-{version}-py3-none-any.whl")

def inventory(root):
    policy=json.loads((root/"docs/engineering/workspace.json").read_bytes())["sdk_packages"]
    manifests={"rust":"Cargo.toml","typescript":"package.json","python":"pyproject.toml"}
    tracked=subprocess.check_output(["git","ls-files","-z","--","sdk"],cwd=root).decode().split("\0")
    found={s for s in tracked if Path(s).name in manifests.values()}
    if set(policy)!=set(SDK_NAMES) or found!={row["manifest"] for row in policy.values()}:
        raise ValueError("Declared and tracked SDK package manifests differ")
    version=json.loads((root/"sdk/contracts.lock.json").read_bytes())["version"]
    files=filenames(version)
    for lang,row in policy.items():
        manifest=root/row["manifest"]
        if manifest.name!=manifests[lang] or not manifest.resolve().is_relative_to((root/"sdk").resolve()):
            raise ValueError("SDK manifest outside its declared package")
        raw=manifest.read_text()
        if lang=="rust":
            doc=tomllib.loads(raw);meta=doc["package"]
            if "workspace" not in doc or any(isinstance(spec,dict) and "path" in spec for spec in doc.get("dependencies",{}).values()):
                raise ValueError("Distributed Rust SDK must build independently")
        elif lang=="python":meta=tomllib.loads(raw)["project"]
        else:meta=json.loads(raw)
        if meta["name"]!=SDK_NAMES[lang] or meta["version"]!=version or row["name"]!=meta["name"]:
            raise ValueError("SDK package identity differs from its contract")
        if not (root/row["lock"]).is_file():raise ValueError("Missing SDK build lock")
    return dict(version=version,packages=policy,files=files)

def safe_member(name):
    path=PurePosixPath(name)
    return bool(name and not path.is_absolute() and ".." not in path.parts and "\\" not in name and "\0" not in name)

def read_regular(path,limit):
    before=path.lstat()
    if not stat.S_ISREG(before.st_mode) or before.st_size>limit or getattr(before,"st_file_attributes",0)&getattr(stat,"FILE_ATTRIBUTE_REPARSE_POINT",0):
        raise ValueError("Expected a bounded regular release file")
    flags=os.O_RDONLY|getattr(os,"O_NOFOLLOW",0)|getattr(os,"O_NONBLOCK",0)|getattr(os,"O_BINARY",0)
    with os.fdopen(os.open(path,flags),"rb") as stream:
        opened=os.fstat(stream.fileno())
        if not os.path.samestat(before,opened) or not stat.S_ISREG(opened.st_mode):raise ValueError("Release file changed")
        data=stream.read(limit+1);end=os.fstat(stream.fileno())
    if len(data)>limit or len(data)!=end.st_size or end.st_mtime_ns!=opened.st_mtime_ns or not os.path.samestat(end,path.lstat()):
        raise ValueError("Release file changed during verification")
    return data

def verify_metadata(data,language,version):
    if language=="python":
        with zipfile.ZipFile(io.BytesIO(data)) as bundle:
            file=f"orange_agent_sdk-{version}.dist-info/METADATA"
            entries=bundle.infolist()
            names={e.filename for e in entries}
            if len(entries)>512 or len(names)!=len(entries) or file not in names or any(not safe_member(s) for s in names):
                raise ValueError("Wheel inventory invalid")
            if sum(x.file_size for x in entries)>32*1024*1024 or bundle.getinfo(file).file_size>65536:
                raise ValueError("Wheel metadata outside development package bounds")
            doc=BytesParser().parsebytes(bundle.read(file))
            if doc.get_all("Name")!=[SDK_NAMES[language]] or doc.get_all("Version")!=[version]:
                raise ValueError("Wheel identifies a different distribution")
        return
    file=f"orange-agent-sdk-{version}/Cargo.toml" if language=="rust" else "package/package.json"
    names=set()
    size=0
    payload=None
    with tarfile.open(fileobj=io.BytesIO(data),mode="r|gz") as bundle:
        for member in bundle:
            if not safe_member(member.name) or member.name in names or len(names)>=512 or not (member.isfile() or member.isdir()):
                raise ValueError("Archive inventory invalid")
            names.add(member.name)
            size+=member.size
            if size>32*1024*1024:raise ValueError("Archive exceeds development package bounds")
            if member.name==file:
                if not member.isfile() or member.size>65536:raise ValueError("Archive metadata invalid")
                payload=bundle.extractfile(member).read()
    if payload is None:raise ValueError("Missing archive manifest")
    meta=tomllib.loads(payload.decode())["package"] if language=="rust" else json.loads(payload)
    if meta["name"]!=SDK_NAMES[language] or meta["version"]!=version:raise ValueError("Archive identifies a different SDK")

def create(root, directory, commit, built):
    head=subprocess.check_output(["git","rev-parse","HEAD"],cwd=root,text=True).strip()
    if head!=commit or subprocess.check_output(["git","status","--porcelain"],cwd=root):
        raise ValueError("Expected the clean SDK producer checkout")
    info=inventory(root);contract=json.loads((root/"sdk/contracts.lock.json").read_bytes())
    if len(built)!=2 or built[0]!=built[1] or set(built[0])!=set(info["files"].values()):
        raise ValueError("Expected two identical builds of the complete package set")
    tree=subprocess.check_output(["git","rev-parse",commit+":sdk"],cwd=root,text=True).strip()
    entries={}
    for language,name in info["files"].items():
        file=directory/name
        if file.is_symlink() or not file.is_file() or sha(file)!=built[0][name]:raise ValueError("Retained artifact changed")
        entries[language]=dict(name=SDK_NAMES[language],filename=name,bytes=file.stat().st_size,sha256=built[0][name])
    manifest=dict(schema="orange-sdk-release.v1",source=commit,sdk_tree=tree,version=info["version"],contract_sha256=contract["contract_sha256"],artifacts=entries)
    return (json.dumps(manifest,sort_keys=True,indent=2)+"\n").encode()

def verify(path,expected):
    if not isinstance(expected,str) or not HASH.fullmatch(expected):raise ValueError("Invalid trusted manifest SHA-256")
    data=read_regular(path,65536)
    if hashlib.sha256(data).hexdigest()!=expected:raise ValueError("Release manifest digest mismatch")
    doc=json.loads(data)
    if set(doc)!={"schema","source","sdk_tree","version","contract_sha256","artifacts"} or doc["schema"]!="orange-sdk-release.v1":
        raise ValueError("Unsupported SDK release manifest")
    if not COMMIT.fullmatch(doc["source"]) or not COMMIT.fullmatch(doc["sdk_tree"]) or not HASH.fullmatch(doc["contract_sha256"]):
        raise ValueError("Invalid SDK source identity")
    names=filenames(doc["version"])
    if set(doc["artifacts"])!=set(names):raise ValueError("Incomplete SDK set")
    for lang,name in names.items():
        r=doc["artifacts"][lang]
        if set(r)!={"name","filename","bytes","sha256"} or r["filename"]!=name or r["name"]!=SDK_NAMES[lang] or not HASH.fullmatch(r["sha256"]):
            raise ValueError("Unexpected SDK artifact identity")
        artifact=path.parent/name
        if type(r["bytes"]) is not int or not 0<r["bytes"]<=32*1024*1024:raise ValueError("Invalid package size")
        data=read_regular(artifact,r["bytes"])
        if len(data)!=r["bytes"] or hashlib.sha256(data).hexdigest()!=r["sha256"]:
            raise ValueError("SDK artifact size or digest mismatch")
        verify_metadata(data,lang,doc["version"])
    return doc

if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest",type=Path,required=True);parser.add_argument("--sha256",required=True)
    args=parser.parse_args();doc=verify(args.manifest,args.sha256)
    print(json.dumps(dict(source=doc["source"],version=doc["version"],verified=sorted(doc["artifacts"]))))
