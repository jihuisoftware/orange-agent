#!/usr/bin/env python3.12
"""A dedicated test peer, real Flutter processes and a gap with no desktop process."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import selectors
import signal
import sqlite3
import subprocess
import tempfile
import time

from environment import ROOT, APP, tool_environment

MODEL='74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


@contextmanager
def fixture(args, root):
    if args.pair:
        path=args.pair
        assert args.device and args.endpoint and path.is_file() and not path.is_symlink()
        assert path.stat().st_uid==os.getuid() and path.stat().st_mode & 0o077==0
        (root/'pair.json').write_bytes(path.read_bytes())
        yield args.device,args.endpoint,'nvidia-llama.cpp'
        return
    runtime=args.runtime.resolve(strict=True)
    build=json.loads((runtime/'build.json').read_text())
    assert build['model_sha256']==MODEL and build['gpu_enabled'] is False
    cfg=dict(bind='127.0.0.1:0',allow_private_lan=False,executable=str(runtime/'build/bin/llama-server'),
             executable_sha256=build['executable_sha256'],model=str(runtime/(MODEL+'.gguf')))
    path=root/'config.json'
    path.write_text(json.dumps(cfg))
    child=subprocess.Popen([args.node.resolve(strict=True),path,root,'--pair',*(['--workspaces'] if args.workspace else [])],cwd=root,
        env={'PATH':'/usr/bin:/bin'},stdout=subprocess.PIPE)
    try:
        with selectors.DefaultSelector() as sel:
            sel.register(child.stdout,selectors.EVENT_READ)
            assert sel.select(20)
            hello=json.loads(child.stdout.readline())
        assert hello['endpoint'].startswith('https://127.0.0.1:')
        yield hello['device'],hello['endpoint'],'cpu-llama.cpp'
    finally:
        if child.poll() is None:
            child.send_signal(signal.SIGINT)
        try:
            assert child.wait(40)==0
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
            raise


def main():
    if not __debug__:
        raise RuntimeError('assertions required')
    p=argparse.ArgumentParser()
    p.add_argument('--transfer',action='store_true',help='Transfer a saved goal to a disposable local node')
    p.add_argument('--capacity',action='store_true',help='Check a full personal queue on a disposable local node')
    p.add_argument('--workspace',action='store_true',help='Verify resumable workspace transfer and execution')
    p.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    mode=p.add_mutually_exclusive_group(required=True)
    mode.add_argument('--node',type=Path)
    mode.add_argument('--pair',type=Path,help='dedicated private offer from a temporary test node only')
    p.add_argument('--runtime',type=Path)
    p.add_argument('--device')
    p.add_argument('--endpoint')
    args=p.parse_args()
    if args.node and not args.runtime:
        p.error('local node requires the pinned test runtime')
    if args.transfer and (not args.node or args.workspace or args.capacity):
        p.error('transfer needs an isolated local node')
    if args.capacity and (not args.node or args.workspace):
        p.error('capacity needs a local node without workspace mode')
    os.umask(0o077)
    env,tools=tool_environment()
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-run-ui-') as folder:
        root=Path(folder)
        with fixture(args,root) as (device,endpoint,backend):
            env.update(ORANGE_RUN_ROOT=folder,ORANGE_RUN_BRIDGE=str(args.bridge.resolve(strict=True)),
                       ORANGE_RUN_DEVICE=device,ORANGE_RUN_ENDPOINT=endpoint,ORANGE_RUN_BACKEND=backend)
            def test(stage):
                env['ORANGE_RUN_STAGE']=stage
                subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test',
                    '--no-pub','--reporter','expanded','acceptance/virtual_project_test.dart' if args.workspace else 'acceptance/owned_runs_test.dart'],
                    env=env,cwd=APP,timeout=360,check=True)
            if args.transfer:
                test('transfer')
                print('PASS goal transfer: approved=2 synced=true sourceUnchanged=true staleBlocked=true')
                return
            if args.capacity:
                test('capacity')
                with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute('SELECT state,completed FROM scheduled_runs').fetchall()==[('queued',0)]*4
                test('capacity-resume')
                with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute('SELECT state,plan,answer FROM scheduled_runs').fetchall()==[('deleted',None,None)]*4
                    assert db.execute('SELECT count(*) FROM peers WHERE revoked=0').fetchone()==(0,)
                with sqlite3.connect((root/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute('SELECT count(*) FROM grants').fetchone()==(0,)
                print('PASS capacity: queued=4 rejected=1 desktopProcesses=2 grants=0 revoked=true')
                return
            test('create')
            (root/'pair.json').unlink(missing_ok=True)
            if args.workspace:
                if args.node:
                    with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                        assert db.execute('SELECT state FROM workspaces').fetchall()==[('uploading',)]
                        assert db.execute('SELECT count(*) FROM workspace_parts').fetchone()==(3,)
                test('resume')
                if args.node:
                    with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                        assert db.execute('SELECT state FROM workspaces').fetchall()==[('deleted',),('deleted',)]
                        assert db.execute('SELECT count(*) FROM workspace_parts').fetchone()==(0,)
                print(json.dumps(dict(transport=backend,desktop_processes=2,inputs=2,
                    execution_reviewed=True,output_checked=True,revoked=True)),flush=True)
                return
            expected=json.loads((root/'expect.json').read_text())
            closed=int(time.time())
            assert closed<expected['start']
            print(f'desktop stopped {expected["start"]-closed}s before start',flush=True)
            # No polling, reconnects, submissions or prompts during execution.
            time.sleep(max(0,expected['start']+18-time.time()))
            if args.node:
                with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute('SELECT state,completed FROM scheduled_runs WHERE id=?',
                                      (expected['id'],)).fetchone()==('completed',2)
            test('resume')
        if args.node:
            with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert db.execute('SELECT count(*),count(answer),count(plan) FROM scheduled_runs').fetchone()==(2,0,0)
                assert db.execute('SELECT count(*) FROM peers WHERE revoked=0').fetchone()==(0,)
            with sqlite3.connect((root/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert db.execute('SELECT state FROM grants').fetchall()==[('released',),('released',)]
        print(json.dumps(dict(backend=backend,client_exit=closed,start=expected['start'],
            desktop_processes=2,approved_steps=2,final_result_verified=True,revoked=True)),flush=True)


if __name__=='__main__':
    main()
