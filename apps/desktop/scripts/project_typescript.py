"""Prepare pinned compiler inputs from the local npm cache, without running npm or package scripts."""
import argparse
import base64
import hashlib
from io import BytesIO
import json
import os
from pathlib import Path
import re
import tarfile

ROOT = Path(__file__).resolve().parents[1]
LOCK = 'crates/desktop-bridge/examples/orange-project/runner/typescript.lock.json'


def payload(raw):
    pins = json.loads(raw)
    output = {'licenses/typescript/packages.json': raw}
    cache = Path(os.environ.get('npm_config_cache', Path.home()/'.npm'))
    for package in pins:
        name = package['archive']
        if not re.fullmatch(r'[a-z0-9.-]+\.tgz', name):
            raise ValueError('invalid package filename')
        expected = base64.b64decode(package['integrity'].removeprefix('sha512-'), validate=True).hex()
        path = cache/'_cacache/content-v2/sha512'/expected[:2]/expected[2:4]/expected[4:]
        if not path.is_file() or path.stat().st_size > 8*1024*1024:
            raise FileNotFoundError(f"Missing pinned npm archive {package['name']}@{package['version']}")
        data = path.read_bytes()
        if hashlib.sha512(data).hexdigest()!=expected or hashlib.sha256(data).hexdigest()!=package['sha256']:
            raise ValueError('pinned package changed: '+name)
        output['archives/'+name] = data
        with tarfile.open(fileobj=BytesIO(data),mode='r:gz') as archive:
            info = json.load(archive.extractfile(package['root']+'/package.json'))
            if any(info[key]!=package[key] for key in ('name','version','license')) or not package['notices']:
                raise ValueError('incorrect package metadata: '+name)
            for item in package['notices']:
                member = archive.getmember(item)
                if not member.isfile() or not member.size or member.size>1024*1024:
                    raise ValueError('notice missing')
                output['licenses/typescript/'+name[:-4]+'/'+Path(item).name]=archive.extractfile(member).read()
    return output


def prepare(root):
    for name,data in payload((ROOT/LOCK).read_bytes()).items():
        path=root/name
        path.parent.mkdir(parents=True,exist_ok=True)
        if path.exists():
            if path.is_symlink() or path.read_bytes()!=data: raise ValueError('existing package mismatch')
        else:
            with path.open('xb') as f: f.write(data)
    return root/'archives'


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--out',type=Path,default=ROOT/'.local/project-typescript')
    os.umask(0o077)
    print(prepare(parser.parse_args().out))
