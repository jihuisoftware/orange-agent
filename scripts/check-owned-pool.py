#!/usr/bin/env python3.12
"""Real paired devices and fresh desktop processes. Supply only a disposable test pairing."""
import argparse
from contextlib import nullcontext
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
from urllib.parse import urlsplit

from environment import APP, ROOT, tool_environment

MODEL='74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


@contextmanager
def running(node,profile,cfg,reopen=False):
    profile.mkdir(mode=0o700,exist_ok=True)
    config=profile/'config.json'
    config.write_text(json.dumps(cfg))
    cmd=[node,config,profile,'--pool']
    if not reopen:
        cmd.append('--pair')
    with subprocess.Popen(cmd,stdout=subprocess.PIPE,cwd=profile,env={'PATH':'/usr/bin:/bin'}) as proc:
        try:
            with selectors.DefaultSelector() as sel:
                sel.register(proc.stdout,selectors.EVENT_READ)
                assert sel.select(20),'node startup timeout'
                ready=json.loads(proc.stdout.readline())
            host=urlsplit(ready['endpoint'])
            assert host.hostname=='127.0.0.1' and host.scheme=='https'
            if reopen:
                assert cfg['bind']==host.netloc
            else:
                cfg['bind']=host.netloc
            yield ready
        finally:
            if proc.poll() is None:
                proc.send_signal(signal.SIGINT)
            try:
                assert proc.wait(45)==0
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise


@contextmanager
def second(args,root,cfg):
    if args.pair:
        assert args.device and args.endpoint
        path=args.pair
        assert not path.is_symlink() and path.is_file() and path.stat().st_uid==os.getuid() and not path.stat().st_mode&0o077
        raw=path.read_bytes()
        info=json.loads(raw)
        assert info['endpoint']==args.endpoint and info['device']==args.device and info['backend']=='nvidia-llama.cpp'
        (root/'b.json').write_bytes(raw)
        yield
    else:
        with running(args.node,root/'b',dict(cfg)):
            (root/'b.json').write_bytes((root/'b/pair.json').read_bytes())
            yield


def main():
    p=argparse.ArgumentParser()
    p.add_argument('--node',type=Path,required=True)
    p.add_argument('--runtime',type=Path,required=True)
    p.add_argument('--extension',action='store_true')
    p.add_argument('--pool-nine',action='store_true',help='Select 9B on a disposable dual-profile GPU peer and verify cancellation')
    p.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    p.add_argument('--pair',type=Path,help='Disposable GPU node pairing; revoked when this test completes')
    p.add_argument('--device')
    p.add_argument('--endpoint')
    args=p.parse_args()
    if not __debug__:raise RuntimeError('Assertions required')
    os.umask(0o077)
    args.node=args.node.resolve(strict=True)
    folder=args.runtime.resolve(strict=True)
    build=json.loads((folder/'build.json').read_bytes())
    assert build['model_sha256']==MODEL and build['gpu_enabled'] is False
    cfg=dict(bind='127.0.0.1:0',allow_private_lan=False,executable=str(folder/'build/bin/llama-server'),
             executable_sha256=build['executable_sha256'],model=str(folder/(MODEL+'.gguf')))
    env,tools=tool_environment()
    env.pop('ORANGE_POOL_MODEL',None)
    if args.pool_nine:
        assert args.pair
        env['ORANGE_POOL_MODEL']='02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d'
    from extensions_fixture import serve,companion
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-pool-test-') as tmp, (serve(companion['Handler']) if args.extension else nullcontext()) as port:
        env.pop('OA_COMPUTE_PORT',None)
        if port:env['OA_COMPUTE_PORT']=str(port)
        root=Path(tmp)
        first=root/'a'
        env.update(ORANGE_POOL_DIR=tmp,ORANGE_POOL_LOCAL_NODE=str(args.node),ORANGE_POOL_BRIDGE=str(args.bridge.resolve(strict=True)))
        def phase(name):
            run=subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
              '--reporter','expanded','acceptance/owned_pool_test.dart'],cwd=APP,env=dict(env,ORANGE_POOL_STAGE=name),
              text=True,timeout=300,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
            if run.returncode:
                # Preserve the first assertion as well as the final failure summary.
                if len(run.stdout)>4500:
                    print(run.stdout[:1800],flush=True)
                print(run.stdout[-4500:],flush=True)
                run.check_returncode()
            assert 'All tests passed!' in run.stdout
            if args.extension and name=='send':assert 'POOL_EXTENSION selected=true revokedBeforeSend=true replayDenied=true' in run.stdout
            for line in run.stdout.splitlines():
                if line.startswith('POOL_'):print(line,flush=True)
        def operator(*cmd):
            return json.loads(subprocess.check_output([args.node,'--control',first,*cmd],timeout=10))
        def count(profile):
            with sqlite3.connect((profile/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                return db.execute('SELECT count(*) FROM tasks').fetchone()[0]
        with second(args,root,dict(cfg)):
            with running(args.node,first,cfg) as ready:
                (root/'a.json').write_bytes((first/'pair.json').read_bytes())
                phase('setup')
                assert count(first)==0
                operator('pause')
                phase('send')
                assert count(first)==0
                assert operator('status')['paused']
            # The selected B node runs independently while no Flutter process exists.
            time.sleep(4)
            phase('offline')
            with running(args.node,first,cfg,reopen=True) as resumed:
                assert resumed['device']==ready['device']
                operator('resume')
                phase('return')
                assert count(first)==1
                assert not operator('status')['peers']
                with sqlite3.connect((first/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute("SELECT state,answer FROM tasks").fetchall()==[('deleted',None)]
                with sqlite3.connect((first/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute("SELECT state,mode FROM grants").fetchall()==[('released','local')]
                    assert db.execute("SELECT state FROM slots").fetchall()==[('idle',)]
                print('POOL_CPU released=1 slotsIdle=1 retainedAnswers=0')
                if not args.pair:
                    assert count(root/'b')==1
            with sqlite3.connect(root/'client/personal-jobs.sqlite') as db:
                for table in ['owned_pool_members','owned_tasks','owned_pool_jobs']:
                    assert db.execute('SELECT count(*) FROM '+table).fetchone()==(0,)
                assert db.execute("SELECT count(*) FROM owned_peers WHERE state='revoked' AND secret=''").fetchone()==(2,)
            print('POOL_CLEAN peers=2 localSecrets=0 retainedJobs=0')


if __name__=='__main__':
    main()
