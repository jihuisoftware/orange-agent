#!/usr/bin/env python3
"""Foreground launcher for the loopback-only macOS personal node package."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile

ROOT=Path(__file__).resolve().parent
MODEL='74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


def verify(path, expected):
    if path.is_symlink() or not path.is_file():
        raise ValueError('Expected a regular local file')
    with path.open('rb') as stream:
        digest=hashlib.sha256()
        for block in iter(lambda:stream.read(1<<20),b''):
            digest.update(block)
    if digest.hexdigest()!=expected:
        raise ValueError('Local input checksum mismatch: '+path.name)


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--state',type=Path,required=True)
    parser.add_argument('--model',type=Path)
    parser.add_argument('--port',type=int,default=43138)
    parser.add_argument('--pool',action='store_true',help='offer idle slots to explicitly paired personal devices')
    parser.add_argument('--workspaces',action='store_true',help='allow separately approved private workspace summaries')
    parser.add_argument('--pair',action='store_true')
    parser.add_argument('--control',nargs='+')
    args=parser.parse_args()
    os.umask(0o077)
    proof=json.loads((ROOT/'manifest.json').read_bytes())
    required={'bin/orange-personal-node','bin/llama-server','owned-node.py','Cargo.lock','README.md'}
    if (proof.get('cpu_only') is not True or proof.get('model')!=MODEL or
            proof.get('inference_guard')!='owner-socket-v1' or not required.issubset(proof['files'])):
        parser.error('Incomplete private CPU node release')
    for name,sha in proof['files'].items():
        path=ROOT/name
        if path.resolve()!=path or ROOT not in path.parents:
            raise ValueError('Invalid node manifest')
        verify(path,sha)
    node=ROOT/'bin/orange-personal-node'
    state=args.state.absolute()
    if not state.exists() and not args.control:
        state.mkdir(mode=0o700)
    if state.is_symlink() or not state.is_dir() or state.stat().st_uid!=os.getuid() or state.stat().st_mode&0o077:
        parser.error('Choose a private 0700 directory')
    state=state.resolve(strict=True)
    if len(os.fsencode(state/'engine/engine.sock'))>100:
        parser.error('Use a shorter private state directory')
    if args.control:
        if args.model or args.pair or args.pool or args.workspaces:
            parser.error('Control mode cannot launch a model')
        os.execv(node,[str(node),'--control',str(state),*args.control])
    if not args.model or not 1024<=args.port<=65535:
        parser.error('A local model and a nonprivileged loopback port are required')
    verify(args.model,MODEL)
    cfg=dict(bind='127.0.0.1:'+str(args.port),allow_private_lan=False,
             executable=str(ROOT/'bin/llama-server'),executable_sha256=proof['files']['bin/llama-server'],
             model=str(args.model.resolve(strict=True)))
    path=state/'owned-launch.json'
    if path.exists() and (path.is_symlink() or json.loads(path.read_bytes())!=cfg):
        parser.error('This directory already has a different profile. Use its original model and port.')
    if not path.exists():
        with tempfile.NamedTemporaryFile(dir=state,delete=False) as tmp:
            tmp.write(json.dumps(cfg).encode())
            tmp.flush()
            os.fsync(tmp.fileno())
        try:
            os.link(tmp.name,path)
        finally:
            Path(tmp.name).unlink()
    if args.pair:
        print('一次性配对文件',state/'pair.json',flush=True)
    command=[str(node),str(path),str(state)]
    if args.pair:
        command.append('--pair')
    if args.pool:
        command.append('--pool')
    if args.workspaces:
        command.append('--workspaces')
    os.execv(node,command)


if __name__=='__main__':
    main()
