"""Deterministic local development archive. No system installation, guest blobs or keys."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import tarfile
import tomllib

ROOT=Path(__file__).resolve().parents[1]
NOTICES='d1e9d50a77e5d570c925adb03afa8a7e9b8c58cf14dff947f6839f35bd757558'
NODE='1cac962e40aa635d027df0682e90b6887c721dbebf2ada2253bf24c2c7c7fb3f'
WASM='4799be8ecea8ba69611d341ac6caeb2c5099a57f4ca568e3ed828c42ac09665a'


def git(*args):
    return subprocess.check_output(['git','-C',ROOT,*args])


def sha(data):
    return hashlib.sha256(data).hexdigest()


def pack(opts):
    if not __debug__ or git('status','--porcelain'):
        raise ValueError('clean source and assertions required')
    rev=git('rev-parse','HEAD').decode().strip()
    def read(name):return git('show',rev+':'+name)
    assert not os.path.samefile(opts.first,opts.second)
    binary=opts.first.read_bytes()
    assert sha(binary)==NODE and binary==opts.second.read_bytes() and binary[:6]==bytes.fromhex('7f454c460201')
    assert b'/private/tmp/oa-cross.' not in binary and bytes(Path.home())+b'/' not in binary
    files={'node':binary,'summary.wasm':opts.wasm.read_bytes(),'Cargo.lock':read('Cargo.lock')}
    assert sha(files['summary.wasm'])==WASM
    for name in ['distribution/personal/workspace.py','contracts/personal-node/workspace_v3.rs',
                 'contracts/personal-node/v1.rs','scripts/check-personal-rust-vm.py','scripts/check-scheduled-node.py',
                 'scripts/check-workspace-node.py','scripts/check-rust-vm-interruption.py','scripts/check-rust-vm-link.py',
                 'examples/personal-workspace/summary.c']:
        files[name]=read(name)
    for name in git('ls-tree','-r','--name-only',rev,'--','distribution/personal/rust-vm','crates/domain/src').decode().splitlines():
        files[name]=read(name)
    files['README.md']=files['distribution/personal/rust-vm/README.md']
    assert sha(opts.notices.read_bytes())==NOTICES
    with tarfile.open(opts.notices) as bundle:
        def extract(name):
            assert not Path(name).is_absolute() and '..' not in Path(name).parts
            member=bundle.getmember('orange-platform/'+name)
            assert member.isfile()
            return bundle.extractfile(member).read()
        assert files['Cargo.lock']==extract('Cargo.lock')
        files['licenses/inventory.json']=extract('licenses/inventory.json')
        inventory=json.loads(files['licenses/inventory.json'])
        packages=inventory['packages']
        assert not inventory['without_packaged_notice']
        assert {(row['name'],row['version'],row['registry_checksum']) for row in packages}=={
            (p['name'],p['version'],p['checksum']) for p in tomllib.loads(files['Cargo.lock'].decode())['package']
            if p.get('source','').startswith('registry+')}
        for row in packages:
            assert row['notice_files']
            for path in row['notice_files']:
                assert path.startswith('licenses/')
                files[path]=extract(path)
    receipt=dict(source=rev,target='x86_64-unknown-linux-musl',node=sha(binary),development_only=True,
                 compiler='1.97.1',zig='0.14.1',protoc='36.2',assumes_existing_node_config=True,
                 vm_default=False,registry_packages=len(packages),notice_source=NOTICES)
    files['preview.json']=(json.dumps(receipt,sort_keys=True,indent=2)+'\n').encode()
    files['SHA256SUMS']=''.join(sha(data)+'  '+name+'\n' for name,data in sorted(files.items())).encode()
    with opts.out.open('xb') as out,gzip.GzipFile(filename='',fileobj=out,mode='wb',mtime=0) as gz,tarfile.open(fileobj=gz,mode='w') as archive:
        for name,data in sorted(files.items()):
            info=tarfile.TarInfo(name)
            info.mode=0o700 if name=='node' else 0o600
            info.size=len(data)
            archive.addfile(info,io.BytesIO(data))
    with tarfile.open(opts.out) as verify:
        assert sorted(files)==verify.getnames()
        assert all(verify.extractfile(k).read()==v for k,v in files.items())
    print(json.dumps(dict(**receipt,archive_sha256=sha(opts.out.read_bytes()),files=len(files))))


if __name__=='__main__':
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    for item in ('first','second','wasm','notices','out'):
        parser.add_argument('--'+item,required=True,type=Path)
    pack(parser.parse_args())
