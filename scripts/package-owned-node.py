#!/usr/bin/env python3.12
"""Create a local CPU-only macOS node archive. No cloud or account binaries."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import platform
import subprocess
import tarfile
import tempfile

from platform_payload import write_archive
from rust_notices import notices

ROOT=Path(__file__).resolve().parents[1]


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git(*args):
    return subprocess.check_output(['git','-C',ROOT,*args])


def main():
    p=argparse.ArgumentParser()
    for name in ('node','backend-bundle','standalone-backend','vendor','output'):
        p.add_argument('--'+name,type=Path,required=True)
    args=p.parse_args()
    if not __debug__ or (platform.system(),platform.machine())!=('Darwin','arm64'):
        raise RuntimeError('macOS ARM64 with assertions required')
    pin='7b4c91f5f671da9aa8ebc77bef05d4a37671a26f'
    revision=git('rev-parse','HEAD').decode().strip()
    git('merge-base','--is-ancestor',pin,revision)
    changes=set(git('diff','--name-only',pin,revision).decode().splitlines())
    if git('status','--porcelain') or changes-{'scripts/package-owned-node.py','scripts/build-owned-macos.py',
            'distribution/personal/owned-node-macos.md','distribution/personal/owned-node.py'}:
        raise ValueError('Unverified changes since the reviewed node build')
    def blob(name):return git('show',revision+':'+name)
    receipt=json.loads((args.node.parent/'receipt.json').read_bytes())
    if receipt!=dict(source=pin,lock=sha(blob('Cargo.lock')),target='aarch64-apple-darwin',
                     rust='1.97.1',protoc='36.2',sha256=sha(args.node.read_bytes()),clean_builds=2):
        raise ValueError('Missing paired clean builds')
    for name in ('node-1','node-2'):
        path=args.node.parent/name
        if path.is_symlink() or sha(path.read_bytes())!=receipt['sha256']:
            raise ValueError('Independent builds differ')
    files={name:blob(name) for name in ('Cargo.lock','contracts/personal-node/v1.rs','contracts/personal-node/run_v2.rs','contracts/personal-node/workspace_v3.rs','contracts/personal-node/pool_v4.rs','contracts/personal-node/README.md')}
    files['owned-node.py']=blob('distribution/personal/owned-node.py')
    files['README.md']=blob('distribution/personal/owned-node-macos.md')
    bundle=args.backend_bundle.resolve(strict=True)
    manifest=json.loads((bundle/'manifest.json').read_bytes())
    source=json.loads(blob('config/local-model.lock.json'))
    if manifest['model']!=source['model'] or manifest['backend_commit']!=source['backend']['commit'] or not manifest['cpu_only'] or manifest['test_model_included']:
        raise ValueError('Unverified CPU bundle')
    for key,path in [('orange-personal-node',args.node),('llama-server',args.standalone_backend)]:
        if path.is_symlink() or not path.is_file():
            raise ValueError(key)
        if key=='orange-personal-node' and sha(path.read_bytes())!='3159046314f52da1e1e8a602ade85dc85fa47649aa2c1ced59dc7886b0e9ad91':raise ValueError('Unreviewed personal pool binary')
        assert subprocess.check_output(['xcrun','lipo','-archs',path],text=True).split()==['arm64']
        subprocess.run(['codesign','--verify','--strict',path],check=True)
        files['bin/'+key]=path.read_bytes()
    for name,entry in manifest['files'].items():
        if name=='llama-server':
            # Dedicated CLI build, not the app-only helper that must inherit
            # a sandbox from its parent. Verify both against the bundle record.
            assert sha((bundle/name).read_bytes())==entry['sha256']
            assert sha(files['bin/llama-server'])==manifest['unsigned_sha256'][name]=='d65c8c8f6ceafff9ba11130ba53e6572e1e0f8f2cc03b3aac6851776f4665a23'
        elif name.startswith('licenses/'):
            target=bundle/name
            assert target.resolve()==target and bundle in target.parents
            files[name]=target.read_bytes()
            assert sha(files[name])==entry['sha256']
    locked,missing=notices(files,args.vendor.resolve(strict=True),files['Cargo.lock'],blob)
    if missing or not locked:raise ValueError('Incomplete Rust notices')
    spec=dict(node_source=pin,packaging=revision,model=source['model']['sha256'],cpu_only=True,
              inference_guard='owner-socket-v1',build=receipt,
              files={n:sha(b) for n,b in sorted(files.items())})
    files['manifest.json']=(json.dumps(spec,indent=2,sort_keys=True)+'\n').encode()
    args.output.mkdir(parents=True,mode=0o700,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.output) as d:
        first=Path(d)/'1.tar.gz'
        second=Path(d)/'2.tar.gz'
        for archive in (first,second):write_archive(archive,files)
        digest=sha(first.read_bytes())
        assert sha(second.read_bytes())==digest
        with tarfile.open(first) as tar:
            assert all(sha(tar.extractfile('orange-platform/'+n).read())==sha(v) for n,v in files.items())
        target=args.output/('orange-owned-node-macos-arm64-'+digest[:16]+'.tar.gz')
        if not target.exists():os.link(first,target)
        assert not target.is_symlink() and sha(target.read_bytes())==digest
        print(json.dumps(dict(source=pin,packaging=revision,archive=target.name,sha256=digest,
            node_sha256=spec['files']['bin/orange-personal-node'],locked=locked,missing=missing,
            identical_archives=2,native_builds=2,public_signed=False)))


if __name__=='__main__':
    main()
