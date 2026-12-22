"""Build a private offline Cargo guest layer from pinned, reviewed input archives."""
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import stat
import shutil
import subprocess
import tarfile
import tempfile

HERE=Path(__file__).resolve().parent
base=runpy.run_path(str(HERE/'build.py'))
record=base['member']
CARGO='cargo-1.97.1-x86_64-unknown-linux-gnu'
LAYER_HASH='4e929f0c4a57abc50e599ec4ce23a98b46ca5b67151b97398655478d289ed75f'
CARGO_HASH='e1be5f5ff7f7f80ca506fb65770b759edbdc6d303781ed71c5de8ec8a8394779'
ARCHIVES={
    "itoa-1.0.18": "8f42a60cbdf9a97f5d2305f08a87dc4e09308d1276d28c869c684d7777685682",
    "form_urlencoded-1.2.2": "cb4cb245038516f5f85277875cdaa4f7d2c9a0fa0468de06ed190163b1581fcf",
    "percent-encoding-2.3.2": "9b4f627cb1b25917193a259e49bdad08f671f8d9708acfd5fe0a8c1455d87220",
    "ryu-1.0.23": "9774ba4a74de5f7b1c1451ed6cd5285a32eddb5cccb8cc655a4e50009e06477f",
    "memchr-2.8.3": "cf8baf1c55e62ffcace7a9f06f4bd9cd3f0c4beb022d3b367256b91b87513d98",
    "base64-0.22.1": "72b3254f16251a8381aa12e40e3c4d2f0199f8c6508fbecb9d91f575e0fbb8c6",
    "fnv-1.0.7": "3f9eec918d3f24069decb9af1554cad7c880e2da24a9afd88aca000531ab82c1"
}
CONFIG=b"""[source.crates-io]
replace-with = "offline"
[source.offline]
directory = "/vendor"
[net]
offline = true
[profile.test]
debug = 0
incremental = false
[target.x86_64-unknown-linux-musl]
linker = "/rust/bin/rust-lld"
rustflags = ["-Clinker-flavor=ld.lld","-Ccodegen-units=1"]
"""


def archive(file,expected):
    if file.is_symlink() or file.stat().st_size>64*1024*1024:
        raise ValueError('archive type or size')
    data=file.read_bytes()
    if hashlib.sha256(data).hexdigest()!=expected:raise ValueError('guest input mismatch')
    return tarfile.open(fileobj=io.BytesIO(data))


def payload(folder,cargo,archives):
    if os.geteuid()==0:raise ValueError('run as owner')
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        init=Path(tmp)/'init'
        subprocess.run(['/usr/bin/gcc','-static','-Wall','-Wextra','-Werror','-O2','-s',
                        '-DORANGE_FROZEN_CARGO','-o',init,HERE/'init.c'],check=True)
        data=io.BytesIO()
        record(data,'cargo-init',stat.S_IFREG|0o555,init.read_bytes())
    with archive(cargo,CARGO_HASH) as package:
        record(data,'rust/bin/cargo',stat.S_IFREG|0o555,package.extractfile(CARGO+'/cargo/bin/cargo').read())
    record(data,'rust/config.toml',stat.S_IFREG|0o444,CONFIG)
    record(data,'vendor',stat.S_IFDIR|0o555)
    for crate_name,expected in sorted(ARCHIVES.items()):
        record(data,'vendor/'+crate_name,stat.S_IFDIR|0o555)
        hashes={}
        parents=set()
        with archive(archives/(crate_name+'.crate'),expected) as package:
            for member in package:
                if not member.isfile():raise ValueError('unexpected archive entry')
                path=Path(member.name)
                if (path.parts[0]!=crate_name or '..' in path.parts or path.as_posix()!=member.name
                            or member.size>8*1024*1024 or member.name.endswith('/.cargo-checksum.json')):raise ValueError('crate path')
                body=package.extractfile(member).read()
                name=path.relative_to(crate_name).as_posix()
                if name in hashes:raise ValueError("duplicate crate member")
                hashes[name]=hashlib.sha256(body).hexdigest()
                for parent in reversed(path.parents):
                    if len(parent.parts)>1 and parent not in parents:
                        parents.add(parent)
                        record(data,'vendor/'+str(parent),stat.S_IFDIR|0o555)
                record(data,'vendor/'+member.name,stat.S_IFREG|0o444,body)
        checksum=json.dumps(dict(package=expected,files=hashes),sort_keys=True).encode()
        record(data,'vendor/'+crate_name+'/.cargo-checksum.json',stat.S_IFREG|0o444,checksum)
    record(data,'TRAILER!!!',0)
    payload=gzip.compress(data.getvalue(),compresslevel=2,mtime=0)
    return payload


PROFILE='bbf92a2eca027b5a06220515484d9a1b0572879dafbb9b7ab5f81b0d40dc1f74'


def assemble(vm,output,cargo,archives):
    if (os.getuid()==0 or vm.absolute()!=vm.resolve() or vm.stat().st_uid!=os.getuid()
            or vm.stat().st_mode&0o077 or os.path.lexists(output)):
        raise ValueError('private owner base and new destination required')
    policy=vm/'profile.json'
    if policy.is_symlink() or base['sha'](policy)!=base['PIN']:raise ValueError('unexpected base')
    files=json.loads(policy.read_bytes())
    if {entry.name for entry in vm.iterdir()}!=set(files)|{'profile.json'}:raise ValueError('unlisted file')
    with tempfile.TemporaryDirectory(dir=output.absolute().parent) as tmp:
        dest=Path(tmp)/'image'
        dest.mkdir(mode=0o700)
        for name,digest in files.items():
            part=vm/name
            if part.is_symlink() or not part.is_file():raise ValueError('unexpected base file')
            shutil.copyfile(part,dest/name)
            if base['sha'](dest/name)!=digest:raise ValueError('base changed')
        (dest/'qemu').chmod(0o500)
        data=payload(dest,cargo,archives)
        if hashlib.sha256(data).hexdigest()!=LAYER_HASH:raise ValueError('unexpected Cargo guest layer')
        (dest/'cargo.gz').write_bytes(data)
        files['cargo.gz']=LAYER_HASH
        manifest=dest/'profile.json'
        manifest.write_text(json.dumps(files,sort_keys=True,indent=2)+'\n')
        if base['sha'](manifest)!=PROFILE:raise ValueError('profile changed')
        dest.rename(output)
    print('cargo-kvm-v2',PROFILE)


if __name__=='__main__':
    import argparse
    os.umask(0o077)
    p=argparse.ArgumentParser()
    for name in ['base','output','cargo','archives']:
        p.add_argument('--'+name,type=Path,required=True)
    args=p.parse_args()
    assemble(args.base,args.output,args.cargo,args.archives)
