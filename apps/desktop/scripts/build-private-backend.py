#!/usr/bin/env python3.12
"""Rebuild the pinned macOS inference helper in isolation, without any model."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from model_bundle import ROOT, binary_info, catalog, digest
from rust_release_paths import reject_private_paths


def prepare(checkout):
    os.umask(0o077)
    commit = catalog()['backend']['commit']
    parent = ROOT/'.local'
    destination = parent/'packaged-backend'/commit
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if destination.parent.resolve()!=destination.parent or destination.is_symlink():
        raise ValueError('Linked backend stage')
    if not destination.exists():
        # Use the exact CPU recipe, upstream tree verification and feature
        # switches of the personal server. Only the temporary build root and
        # compiler path mappings differ. Never modify the Worker test backend.
        with tempfile.TemporaryDirectory(prefix='oa-backend-',dir='/private/tmp') as temp:
            work=Path(temp).resolve()
            for name in ('scripts/prepare-local-model.py','config/local-model.lock.json'):
                (work/name).parent.mkdir()
                shutil.copyfile(ROOT.parents[1]/'server'/name,work/name)
            flags=f'-ffile-prefix-map={work}=/orange-llama'
            env=dict(os.environ,CFLAGS=flags,CXXFLAGS=flags,ZERO_AR_DATE='1',TZ='UTC')
            subprocess.run([sys.executable,'-B',work/'scripts/prepare-local-model.py',
                            'build','--source-checkout',checkout,'--target','llama-server'],
                           cwd=work,env=env,check=True,timeout=1500)
            output=work/'.local/model-runtime'
            binary=output/'build/bin/llama-server'
            reject_private_paths(binary.read_bytes(),work,ROOT.parents[1])
            binary_info(binary)
            with tempfile.TemporaryDirectory(dir=destination.parent) as stage:
                out=Path(stage)/'payload'
                out.mkdir()
                shutil.copy2(binary,out/'llama-server')
                shutil.copyfile(output/'build.json',out/'build.json')
                out.rename(destination)
    binary=destination/'llama-server'
    if binary.is_symlink() or (destination/'build.json').is_symlink():
        raise ValueError('Linked backend payload')
    data=json.loads((destination/'build.json').read_bytes())
    if (data['backend_commit']!=commit or data['gpu_enabled'] is not False or
            data['executable_sha256']!=digest(binary) or data['target']!='llama-server'):
        raise ValueError('Backend manifest mismatch')
    reject_private_paths(binary.read_bytes(),ROOT.parents[1])
    binary_info(binary)
    subprocess.run(['codesign','--verify','--strict',binary],check=True)
    print(json.dumps(data,sort_keys=True))


if __name__=='__main__':
    cli=argparse.ArgumentParser()
    cli.add_argument('--checkout',type=Path,required=True)
    prepare(cli.parse_args().checkout.resolve(strict=True))
