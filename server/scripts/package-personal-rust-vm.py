"""Deterministic local development archive. No system installation, guest blobs or keys."""
import argparse
import gzip
import hashlib
import io
import json
import os
import runpy
from pathlib import Path
import subprocess
import tarfile
import tomllib

ROOT=Path(__file__).resolve().parents[1]
NOTICES='d1e9d50a77e5d570c925adb03afa8a7e9b8c58cf14dff947f6839f35bd757558'
NODE='a4275d99649d41c62f4eb26e067eded2a46bdbc9131220b5c71823b2b8ba6acc'
COMPANION='ad2edd981280519eb81c2e98ca3df6ff96c289cc90bf03c00fb374a2e311ccb8'
WASM='4799be8ecea8ba69611d341ac6caeb2c5099a57f4ca568e3ed828c42ac09665a'


def git(*args):
    return subprocess.check_output(['git','-C',ROOT,*args])


def sha(data):
    return hashlib.sha256(data).hexdigest()


def pack(opts):
    if not __debug__ or git('status','--porcelain','--','.', '../core', '../Cargo.lock', '../services/worker'):
        raise ValueError('clean source and assertions required')
    rev=git('rev-parse','HEAD').decode().strip()
    def read(name):
        path = name if name == 'Cargo.lock' else './' + name
        return git('show',rev+':'+path)
    assert not os.path.samefile(opts.first,opts.second)
    binary=opts.first.read_bytes()
    assert sha(binary)==NODE and binary==opts.second.read_bytes() and binary[:6]==bytes.fromhex('7f454c460201')
    assert b'/private/tmp/oa-cross.' not in binary and bytes(Path.home())+b'/' not in binary
    files={'node':binary,'summary.wasm':opts.wasm.read_bytes(),'Cargo.lock':read('Cargo.lock')}
    assert sha(files['summary.wasm'])==WASM
    for name in ['contracts/personal-node/cargo_layout.rs','scripts/check-personal-cargo-vm.py','distribution/personal/workspace.py','contracts/personal-node/workspace_v3.rs',
                 'contracts/personal-node/v1.rs','scripts/check-personal-rust-vm.py','scripts/check-scheduled-node.py',
                 'scripts/check-workspace-node.py','scripts/check-rust-vm-interruption.py','scripts/check-rust-vm-link.py',
                 'examples/personal-workspace/summary.c']:
        files[name]=read(name)
    for name in git('ls-tree','-r','--name-only',rev,'--','distribution/personal/rust-vm').decode().splitlines():
        files[name]=read(name)
    for name in git('ls-tree','--full-tree','-r','--name-only',rev,'--','core/domain/src').decode().splitlines():
        files['crates/'+name.removeprefix('core/')]=git('show',rev+':'+name)
    files['README.md']=files['distribution/personal/rust-vm/README.md']
    assert sha(opts.notices.read_bytes())==NOTICES
    with tarfile.open(opts.notices) as bundle:
        def extract(name):
            assert not Path(name).is_absolute() and '..' not in Path(name).parts
            member=bundle.getmember('orange-platform/'+name)
            assert member.isfile()
            return bundle.extractfile(member).read()

        files['licenses/inventory.json']=extract('licenses/inventory.json')
        inventory=json.loads(files['licenses/inventory.json'])
        packages=inventory['packages']
        assert not inventory['without_packaged_notice']

        for row in packages:
            assert row['notice_files']
            for path in row['notice_files']:
                assert path.startswith('licenses/')
                files[path]=extract(path)
    required={(p['name'],p['version'],p['checksum']) for p in tomllib.loads(files['Cargo.lock'].decode())['package']
              if p.get('source','').startswith('registry+')}
    existing={(p['name'],p['version'],p['registry_checksum']) for p in packages}
    assert existing<=required and sha(opts.companion.read_bytes())==COMPANION
    with tarfile.open(opts.companion) as bundle:
        def companion(name):
            assert not Path(name).is_absolute() and '..' not in Path(name).parts
            item=bundle.getmember('Orange-Project/'+name)
            assert item.isfile()
            return bundle.extractfile(item).read()
        for row in json.loads(companion('licenses/inventory.json'))['packages']:
            key=(row['name'],row['version'],row['registry_checksum'])
            if key in required-existing:
                assert row['notice_files']
                for path in row['notice_files']:
                    assert path.startswith('licenses/')
                    files[path]=companion(path)
                packages.append(row)
                existing.add(key)
        assert existing==required and len(packages)==len(required)
        for item in bundle:
            if item.isfile() and item.name.startswith('Orange-Project/workspace/'):
                name=item.name.removeprefix('Orange-Project/')
                files[name]=companion(name)
        pins=runpy.run_path(str(ROOT/'distribution/personal/rust-vm/cargo_layer.py'))['ARCHIVES']
        assert pins==runpy.run_path(str(ROOT/'distribution/personal/workspace.py'))['ARCHIVES']
        cache=Path(os.environ.get('CARGO_HOME',Path.home()/'.cargo'))/'registry/cache'
        for label,checksum in sorted(pins.items()):
            name,version=label.rsplit('-',1)
            assert (name,version,checksum) in existing
            item,=cache.glob('index.crates.io-*/'+label+'.crate')
            assert item.is_file() and not item.is_symlink()
            raw=item.read_bytes()
            assert sha(raw)==checksum
            files['archives/'+label+'.crate']=raw
    packages.sort(key=lambda row:(row['name'],row['version']))
    files['licenses/inventory.json']=(json.dumps(inventory,sort_keys=True,indent=2)+'\n').encode()
    receipt=dict(source=rev,target='x86_64-unknown-linux-musl',node=sha(binary),development_only=True,
                 compiler='1.97.1',zig='0.14.1',protoc='36.2',assumes_existing_node_config=True,
                 vm_default=False,cargo_default=False,companion=COMPANION,registry_packages=len(packages),notice_source=NOTICES)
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
    for item in ('first','second','wasm','notices','companion','out'):
        parser.add_argument('--'+item,required=True,type=Path)
    pack(parser.parse_args())
