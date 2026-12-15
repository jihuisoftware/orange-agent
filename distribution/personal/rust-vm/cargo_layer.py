"""Build a private offline Cargo guest layer from pinned, reviewed input archives."""
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import runpy
import stat
import subprocess
import tarfile
import tempfile

HERE=Path(__file__).resolve().parent
base=runpy.run_path(str(HERE/'build.py'))
record=base['member']
CARGO='cargo-1.97.1-x86_64-unknown-linux-gnu'
LAYER_HASH='95bd89fe54d9258da9e19b2d34453cbcf79fcb114baa8316565560f1db9f0ee5'
CARGO_HASH='e1be5f5ff7f7f80ca506fb65770b759edbdc6d303781ed71c5de8ec8a8394779'
CRATE='itoa-1.0.18'
CRATE_HASH='8f42a60cbdf9a97f5d2305f08a87dc4e09308d1276d28c869c684d7777685682'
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


def layer(folder,cargo,crate):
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
    record(data,'vendor/'+CRATE,stat.S_IFDIR|0o555)
    hashes={}
    parents=set()
    with archive(crate,CRATE_HASH) as package:
        for member in package:
            if not member.isfile():raise ValueError('unexpected archive entry')
            path=Path(member.name)
            if path.parts[0]!=CRATE or '..' in path.parts:raise ValueError('crate path')
            body=package.extractfile(member).read()
            name=path.relative_to(CRATE).as_posix()
            hashes[name]=hashlib.sha256(body).hexdigest()
            for parent in reversed(path.parents):
                if len(parent.parts)>1 and parent not in parents:
                    parents.add(parent)
                    record(data,'vendor/'+str(parent),stat.S_IFDIR|0o555)
            record(data,'vendor/'+member.name,stat.S_IFREG|0o444,body)
    checksum=json.dumps(dict(package=CRATE_HASH,files=hashes),sort_keys=True).encode()
    record(data,'vendor/'+CRATE+'/.cargo-checksum.json',stat.S_IFREG|0o444,checksum)
    record(data,'TRAILER!!!',0)
    payload=gzip.compress(data.getvalue(),compresslevel=2,mtime=0)
    if hashlib.sha256(payload).hexdigest()!=LAYER_HASH:raise ValueError('unexpected Cargo guest layer')
    return payload
