#!/usr/bin/env python3.12
"""Import only reviewed, committed personal transport libraries. No service binaries."""
from pathlib import Path
import argparse
import hashlib
import json
import re
import subprocess
import tomllib
import tempfile

ROOT=Path(__file__).resolve().parents[1]
LOCK=ROOT/'config/orange-network.lock.json'
MEMBERS=['crates/orange-network','crates/orange-network-protocol']
DEPS=['orange-network-protocol','iroh','serde','serde_json','tokio','uuid','thiserror','sha2','hex']
FILES={p+'/'+rel for p in MEMBERS for rel in ['Cargo.toml','src/lib.rs']}

def sha(raw):
    return hashlib.sha256(raw).hexdigest()

def sources(server,commit):
    def blob(rel):
        return subprocess.check_output(['git','show',commit+':'+rel],cwd=server)
    exact={path:blob(path) for path in sorted(FILES)}
    cargo=blob('Cargo.toml').decode()
    # Retain only the root controls and dependencies used by these two libraries.
    meta=tomllib.loads(cargo)['workspace']
    parts=['[workspace]','members = '+json.dumps(MEMBERS),'resolver = '+json.dumps(meta['resolver']),'','[workspace.package]']
    parts.extend(key+' = '+json.dumps(value) for key,value in meta['package'].items())
    parts.extend(['','[workspace.dependencies]'])
    for key in DEPS:
        line,=re.findall('^'+re.escape(key)+' = .+$',cargo,re.M)
        parts.append(line)
    for name,options in meta['lints'].items():
        parts.extend(['','[workspace.lints.'+name+']'])
        for key,value in options.items():
            if not isinstance(value,str):raise ValueError('Unsupported lint transformation')
            parts.append(key+' = '+json.dumps(value))
    exact['Cargo.toml']=('\n'.join(parts)+'\n').encode()
    return exact

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--server',type=Path)
    p.add_argument('--import-commit')
    args=p.parse_args()
    if args.import_commit:
        rev=args.import_commit
        if not args.server or not re.fullmatch('[a-f0-9]{40}',rev):
            raise ValueError('An explicit server repository and immutable commit are required')
        src=sources(args.server,rev)
        pin=dict(producer_repository='orange-agent-server',producer_commit=rev,
                 vendor_directory='vendor/network-'+rev[:12],sha256={name:sha(data) for name,data in src.items()})
        if LOCK.exists():
            pin["enrollment"]=json.loads(LOCK.read_bytes())["enrollment"]
        dest=ROOT/pin['vendor_directory']
        if not dest.exists():
            with tempfile.TemporaryDirectory(dir=ROOT/'vendor') as tmp:
                for name,raw in src.items():
                    target=Path(tmp)/'sdk'/name
                    target.parent.mkdir(parents=True,exist_ok=True)
                    target.write_bytes(raw)
                (Path(tmp)/'sdk').rename(dest)
        if dest.is_symlink() or any(not (dest/name).is_file() or sha((dest/name).read_bytes())!=value for name,value in pin['sha256'].items()):
            raise ValueError('Different import already exists')
        LOCK.write_text(json.dumps(pin,sort_keys=True,indent=2)+'\n')
    pin=json.loads(LOCK.read_bytes())
    rev=pin['producer_commit']
    if (pin['producer_repository']!='orange-agent-server' or not re.fullmatch('[a-f0-9]{40}',rev) or
        pin['vendor_directory']!='vendor/network-'+rev[:12] or set(pin['sha256'])!=FILES|{'Cargo.toml'}):
        raise ValueError('Invalid SDK lock')
    folder=ROOT/pin['vendor_directory']
    entries=list(folder.rglob('*'))
    if (folder.is_symlink() or not folder.resolve().is_relative_to(ROOT/'vendor') or any(f.is_symlink() for f in entries)
            or {f.relative_to(folder).as_posix() for f in entries if not f.is_dir()}!=set(pin['sha256'])):
        raise ValueError('Unexpected network SDK content')
    for name,digest in pin['sha256'].items():
        if sha((folder/name).read_bytes())!=digest:raise ValueError('Changed SDK source')
    if args.server and pin['sha256']!={k:sha(v) for k,v in sources(args.server,rev).items()}:
        raise ValueError('Transport source differs from the pinned server producer')
    wire=pin["enrollment"]
    if (wire["source"]!="contracts/personal-node/network_v1.rs" or
            wire["snapshot"]!="crates/desktop-bridge/src/host/owned_node/network_wire.rs" or
            not re.fullmatch('[0-9a-f]{40}',wire['producer_commit'])):
        raise ValueError("Unrecognized enrollment wire")
    raw=(ROOT/wire["snapshot"]).read_bytes()
    if sha(raw)!=wire["sha256"] or (args.server and raw!=subprocess.check_output(
            ["git","show",wire["producer_commit"]+":"+wire["source"]],cwd=args.server)):
        raise ValueError("Unpinned enrollment contract")
    item=tomllib.loads((ROOT/'Cargo.toml').read_text())['workspace']['dependencies']['orange-network']
    if item!={'path':pin['vendor_directory']+'/crates/orange-network','version':'=0.1.0'}:
        raise ValueError('Cargo path not bound to SDK')
    print('PASS pinned personal network source',rev)


if __name__=='__main__':
    main()
