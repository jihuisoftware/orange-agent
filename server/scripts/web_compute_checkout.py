"""Build a private loopback compute client without relying on a mutable dist directory."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

def sha(file):
    with file.open("rb") as stream:return hashlib.file_digest(stream,"sha256").hexdigest()

@contextmanager
def built_compute_web(source,node,cache=None):
    source=source.resolve(strict=True);app=source/"apps/web"
    if not (app/"scripts/real-compute-driver.mjs").is_file() or not (app/"package-lock.json").is_file():
        raise ValueError("Expected the selected Web application's sources and dependency lock")
    selected=[source/"scripts/check.mjs",source/"scripts/local-tls.py",app/"package.json",app/"package-lock.json",app/"index.html",app/"tsconfig.json"]
    selected.extend(app.glob("*.ts"))
    for tree in [source/"docs/contracts",app/"src",app/"tests",app/"scripts",app/"public"]:
        if tree==app/"public" and not tree.exists():continue
        if not tree.is_dir() or tree.resolve()!=tree:raise ValueError("Missing or linked Web input directory")
        selected.extend(p for p in tree.rglob("*") if p.is_file() or p.is_symlink())
    files=sorted(set(selected))
    if any(f.is_symlink() or f.resolve()!=f or not f.is_file() for f in files):raise ValueError("Expected regular files within the selected Web source")
    npm=node.parent/"../lib/node_modules/npm/bin/npm-cli.js"
    cache=Path(cache or os.environ.get("NPM_CONFIG_CACHE") or source/".local/npm-cache").resolve(strict=True)
    env=dict(os.environ,PATH=str(node.parent)+os.pathsep+os.environ.get("PATH",""),NPM_CONFIG_CACHE=str(cache),NPM_CONFIG_OFFLINE="true",
             NPM_CONFIG_AUDIT="false",NPM_CONFIG_FUND="false",TZ="UTC")
    with tempfile.TemporaryDirectory(prefix="orange-private-compute-web-") as raw:
        checkout=Path(raw).resolve();hashes={}
        for f in files:
            rel=f.relative_to(source);out=checkout/rel;out.parent.mkdir(parents=True,exist_ok=True);shutil.copyfile(f,out);hashes[rel.as_posix()]=sha(out)
        if any(sha(source/rel)!=digest for rel,digest in hashes.items()):raise ValueError("Selected Web source changed while snapshotting")
        working=checkout/"apps/web";dist=working/"dist";assert not dist.exists() and not (working/"node_modules").exists()
        subprocess.run([node,npm,"ci","--offline","--ignore-scripts","--no-audit","--no-fund"],cwd=working,env=env,check=True)
        subprocess.run([node,checkout/"scripts/check.mjs"],cwd=checkout,env=env,check=True)
        manifest=dist/".vite/manifest.json"
        if not (dist/"index.html").is_file() or not manifest.is_file():raise ValueError("Web build did not produce the static site")
        for entry in json.loads(manifest.read_bytes()).values():
            for name in (entry["file"],*entry.get("css",[]),*entry.get("assets",[])):
                f=(dist/name).resolve(strict=True)
                if not f.is_relative_to(dist) or not f.is_file():raise ValueError("Broken asset in the Vite manifest")
        evidence=dict(private_web_build=True,consumed_preexisting_dist=False,source_files=len(hashes),
            source_inputs_sha256=hashlib.sha256(json.dumps(hashes,sort_keys=True,separators=(",",":")).encode()).hexdigest(),
            lock_sha256=hashes["apps/web/package-lock.json"],index_sha256=sha(dist/"index.html"))
        yield checkout,evidence
