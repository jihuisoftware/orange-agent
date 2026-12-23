#!/usr/bin/env python3.12
"""Package the tested x86_64 private preview. No model weights or credentials."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import tarfile
import tomllib

ROOT=Path(__file__).resolve().parents[1]
SOURCE=ROOT/'distribution/personal'
REV='ded7623ef21a47bc44fc777d112c4d587ec80e2a'


def digest(data):
    return hashlib.sha256(data).hexdigest()


def main():
    p=argparse.ArgumentParser()
    p.add_argument('--node',type=Path,required=True)
    p.add_argument('--module',type=Path,required=True)
    p.add_argument('--output',type=Path,required=True)
    args=p.parse_args()
    os.umask(0o077)
    pins=runpy.run_path(str(SOURCE/'linux-node.py'))['PINS']
    files={name:(SOURCE/name).read_bytes() for name in ['run-llama12','linux-node.py','linux-node.md','switch-node.py','workspace.py']}
    files['node']=args.node.read_bytes()
    files['summary.wasm']=args.module.read_bytes()
    if (any(digest(files[name])!=pins[name] for name in ['node','run-llama12'])
            or digest(files['summary.wasm'])!='4799be8ecea8ba69611d341ac6caeb2c5099a57f4ca568e3ed828c42ac09665a'):
        raise ValueError('unreviewed binary')
    files['summary.c']=(ROOT/'examples/personal-workspace/summary.c').read_bytes()
    files['workspace.md']=(ROOT/'contracts/personal-node/README.md').read_bytes()
    for name in ('v1.rs','run_v2.rs','workspace_v3.rs','pool_v4.rs'):
        files[name]=(ROOT/'contracts/personal-node'/name).read_bytes()
    files['Cargo.lock']=(ROOT.parent/'Cargo.lock').read_bytes()
    notices=json.loads((ROOT/'distribution/notices/rust/provenance.json').read_bytes())
    deps={}
    for package in tomllib.loads(files['Cargo.lock'].decode())['package']:
        name,version=package['name'],package['version']
        if not (name.startswith('wasmi') or name in ('string-interner','wasmparser')):
            continue
        key=name+'-'+version
        origin=notices.get(key)
        deps[key]=dict(sha256=package['checksum'],source=origin)
        if origin:
            for record in [origin,*origin.get('additional_notices',[])]:
                f=ROOT/record['local']
                body=f.read_bytes()
                if digest(body)!=record['sha256']:
                    raise ValueError('unverified license')
                files['licenses/'+f.parent.name+'/'+f.name]=body
        else:
            homes=Path(os.environ.get('CARGO_HOME',Path.home()/'.cargo'))/'registry/cache'
            path,=homes.glob('index.crates.io-*/'+key+'.crate')
            if digest(path.read_bytes())!=package['checksum']:
                raise ValueError('invalid dependency checksum')
            with tarfile.open(path) as crate:
                for item in crate:
                    if item.isfile() and Path(item.name).name.startswith('LICENSE'):
                        files['licenses/'+key+'/'+Path(item.name).name]=crate.extractfile(item).read()
    files['preview.json']=(json.dumps(dict(node_source=REV,target='x86_64-unknown-linux-musl',
        workspace_default=False,pool_default=False,module_sha256=digest(files['summary.wasm']),added_dependencies=deps),
        sort_keys=True,indent=2)+'\n').encode()
    files['SHA256SUMS']=''.join(digest(body)+'  '+name+'\n' for name,body in sorted(files.items())).encode()
    with args.output.open('xb') as stream,gzip.GzipFile(fileobj=stream,filename='',mode='wb',mtime=0) as gz,tarfile.open(fileobj=gz,mode='w') as archive:
        for name,body in sorted(files.items()):
            item=tarfile.TarInfo(name)
            item.mode=0o700 if name in ('node','run-llama12') else 0o600
            item.size=len(body)
            archive.addfile(item,io.BytesIO(body))
    with tarfile.open(args.output) as verify:
        if not all(verify.extractfile(name).read()==body for name,body in files.items()):
            raise ValueError('archive readback failed')
    print(args.output.name,len(files),digest(args.output.read_bytes()))


if __name__=='__main__':
    main()
