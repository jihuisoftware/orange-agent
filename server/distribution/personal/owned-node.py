#!/usr/bin/env python3
"""Foreground launcher for the loopback-only macOS personal node package."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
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
    modes=parser.add_mutually_exclusive_group()
    modes.add_argument('--control',nargs='+')
    modes.add_argument('--check-recovery',action='store_true',help='inspect local CPU recovery evidence without starting a model')
    args=parser.parse_args()
    os.umask(0o077)
    proof=json.loads((ROOT/'manifest.json').read_bytes())
    required={'bin/orange-personal-node','bin/llama-server','owned-node.py','Cargo.lock','README.md'}
    if (proof.get('cpu_only') is not True or proof.get('model')!=MODEL or
            proof.get('inference_guard')!='owner-pipe-v3' or not required.issubset(proof['files'])):
        parser.error('Incomplete private CPU node release')
    for name,sha in proof['files'].items():
        path=ROOT/name
        if path.resolve()!=path or ROOT not in path.parents:
            raise ValueError('Invalid node manifest')
        verify(path,sha)
    node=ROOT/'bin/orange-personal-node'
    state=args.state.absolute()
    if not state.exists() and not (args.control or args.check_recovery):
        state.mkdir(mode=0o700)
    if state.is_symlink() or not state.is_dir() or state.stat().st_uid!=os.getuid() or state.stat().st_mode&0o077:
        parser.error('Choose a private 0700 directory')
    state=state.resolve(strict=True)
    if len(os.fsencode(state/'engine/engine.sock'))>100:
        parser.error('Use a shorter private state directory')
    path=state/'owned-launch.json'
    if args.check_recovery:
        if args.model or args.pair or args.pool or args.workspaces:
            parser.error('Recovery inspection only accepts --state')
        if (not path.is_file() or path.is_symlink() or path.stat().st_uid!=os.getuid()
                or path.stat().st_nlink!=1 or path.stat().st_mode&0o077 or path.stat().st_size>16384):
            parser.error('Private launch profile unavailable')
        try:
            cfg=json.loads(path.read_bytes())
            if (cfg['executable_sha256']!=proof['files']['bin/llama-server'] or
                    cfg['executable']!=str(ROOT/'bin/llama-server') or cfg.get('nvidia') is not None):
                raise ValueError('profile mismatch')
            observed=subprocess.check_output([node,'--check-recovery',state,path],timeout=12,
                                               stderr=subprocess.DEVNULL)
            status=json.loads(observed)['recovery']
        except (OSError,ValueError,KeyError,TypeError,subprocess.SubprocessError):
            status='unconfirmed'
        messages={
            'clean':'没有发现待清理的模型状态。启动时仍须核对资源。',
            'node_locked':'节点或监督进程仍持锁。请先用 --control status 查询，稍后再检查。',
            'lease_held':'模型执行锁仍被占用。请等待进程退出，不要删除锁文件。',
            'process_present':'原进程编号仍被占用。无法确认退出，请勿依据旧编号终止进程。',
            'socket_active':'无法确认本机模型套接字已关闭。请保留现场并稍后复查。',
            'startup_incomplete':'模型启动记录不完整，无法确认进程身份。已阻止复用，请保留原状态目录。',
            'socket_unverified':'启动中断前未能核对套接字身份。节点不会删除该文件或复用资源，请保留原状态目录。',
            'ready_to_recover':'退出证据已匹配。请用原启动命令重启并核对原任务，未确认的任务不会重跑。',
            'unconfirmed':'证据不完整或配置不符。请保留原状态目录，核对节点包和目录权限。',
        }
        if not isinstance(status,str) or status not in messages:
            status='unconfirmed'
        print(json.dumps(dict(recovery=status,message=messages[status]),ensure_ascii=False))
        return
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
