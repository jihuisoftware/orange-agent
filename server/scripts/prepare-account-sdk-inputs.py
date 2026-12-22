#!/usr/bin/env python3.12
"""Populate and verify the server-owned SDK build inputs without frontend checkouts."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from urllib.parse import urlsplit
from urllib.request import urlopen

ROOT=Path(__file__).resolve().parents[1]
SDK=ROOT/"sdk"


def sha(path):
    with path.open("rb") as stream:return hashlib.file_digest(stream,"sha256").hexdigest()


def wheel_input(folder,tools,source,fetch):
    name=tools["build_wheel"]
    expected=tools["build_wheel_sha256"]
    filename=folder/name
    if filename.is_symlink():raise ValueError("Linked SDK build input")
    if filename.exists():
        if sha(filename)!=expected:raise ValueError("SDK wheel differs from the toolchain lock")
        return filename
    if source is None and not fetch:raise ValueError("Supply the pinned build wheel or allow the initial fetch")
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        copy=Path(temp)/name
        if source is not None:
            if source.name!=name or not source.is_file():raise ValueError("Wrong SDK build wheel")
            shutil.copyfile(source,copy)
        else:
            project,version=name.split("-")[:2]
            with urlopen(f"https://pypi.org/pypi/{project}/{version}/json",timeout=20) as response:
                release=json.load(response)
            selected,=[f for f in release["urls"] if f["filename"]==name and f["digests"]["sha256"]==expected]
            asset=urlsplit(selected["url"])
            if asset.scheme!="https" or asset.netloc!="files.pythonhosted.org" or asset.path.rsplit("/",1)[-1]!=name:
                raise ValueError("Unexpected PyPI file origin")
            with urlopen(asset.geturl(),timeout=30) as response,copy.open("xb") as out:
                shutil.copyfileobj(response,out)
        if sha(copy)!=expected:raise ValueError("SDK wheel integrity check failed")
        try:os.link(copy,filename)
        except FileExistsError:
            if filename.is_symlink() or sha(filename)!=expected:raise ValueError("Conflicting SDK wheel")
    return filename


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--environment",type=Path,default=ROOT/".local")
    p.add_argument("--wheel-source",type=Path,help="Existing lock-matched wheel for an entirely offline import")
    p.add_argument("--fetch",action="store_true",help="Allow official registry downloads for missing locked inputs")
    a=p.parse_args()
    private=a.environment.resolve()
    cache=private/"account-sdk-npm"
    wheels=private/"account-sdk-wheelhouse"
    for directory in (cache,wheels):directory.mkdir(parents=True,exist_ok=True)
    tools=json.loads((SDK/"toolchain.lock.json").read_bytes())
    wheel=wheel_input(wheels,tools,a.wheel_source,a.fetch)
    node=Path(shutil.which("node") or "node")
    if subprocess.check_output([node,"--version"],text=True).strip()!="v"+tools["node"]:
        node=Path.home()/".nvm/versions/node"/("v"+tools["node"])/"bin/node"
    if subprocess.check_output([node,"--version"],text=True).strip()!="v"+tools["node"]:
        raise ValueError("SDK Node version differs")
    lock=SDK/"typescript/package-lock.json"
    metadata=json.loads(lock.read_bytes())
    for path,entry in metadata["packages"].items():
        if path and (not entry.get("resolved","").startswith("https://registry.npmjs.org/") or not entry.get("integrity","").startswith("sha512-")):
            raise ValueError("Expected pinned official npm tarballs")
    compiler=metadata["packages"]["node_modules/typescript"]["version"]
    env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ["PATH"])
    with tempfile.TemporaryDirectory(dir=private,prefix="sdk-compiler-") as temp:
        work=Path(temp)
        shutil.copyfile(lock,work/lock.name);shutil.copyfile(SDK/"typescript/package.json",work/"package.json")
        cmd=[node.parent/"npm","ci","--ignore-scripts","--no-audit","--no-fund","--registry","https://registry.npmjs.org",
             "--fetch-retries=1","--fetch-timeout=20000","--cache",cache]
        if not a.fetch:cmd.append("--offline")
        subprocess.run(cmd,cwd=work,env=env,check=True,timeout=180)
        actual=subprocess.check_output([work/"node_modules/.bin/tsc","--version"],cwd=work,env=env,text=True).strip()
        if actual!="Version "+compiler:raise ValueError("Different TypeScript compiler")
    print(json.dumps(dict(node=tools["node"],typescript=compiler,npm_cache=str(cache),npm_lock_sha256=sha(lock),
                    wheelhouse=str(wheels),wheel=wheel.name,wheel_sha256=sha(wheel),network_permitted=a.fetch)),flush=True)


if __name__=="__main__":main()
