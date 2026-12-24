"""Exercise the release bridge across actual loopback node downtime and revocations."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import tempfile

from environment import APP, ROOT, tool_environment


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--codex',action='store_true',help='Test a Codex request on one disposable loopback peer')
    parser.add_argument('--receipts',action='store_true',help='Run the separate lost acknowledgement scenario')
    for name in ('node', 'bridge', 'runtime'):
        parser.add_argument('--'+name, type=Path, required=True)
    parser.add_argument('--follow-up',action='store_true',help='With --codex, authorize and verify a second isolated question')
    args = parser.parse_args()
    if args.follow_up and not args.codex:
        parser.error('--follow-up requires --codex')
    if args.codex and (args.receipts or not os.getenv('ORANGE_CODEX_BIN')):
        parser.error('Use --codex on its own with a verified engine')
    if not __debug__:
        raise RuntimeError('assertions required')
    os.umask(0o077)
    pool = runpy.run_path(str(ROOT/'scripts/check-owned-pool.py'))
    node = args.node.resolve(strict=True)
    runtime = args.runtime.resolve(strict=True)
    bridge = args.bridge.resolve(strict=True)
    build = json.loads((runtime/'build.json').read_bytes())
    assert build['model_sha256'] == pool['MODEL'] and not build['gpu_enabled']
    model = runtime/(pool['MODEL']+'.gguf')
    with model.open('rb') as stream:
        assert hashlib.file_digest(stream, 'sha256').hexdigest() == pool['MODEL']
    cfg = dict(bind='127.0.0.1:0',allow_private_lan=False,
               executable=str(runtime/'build/bin/llama-server'),
               executable_sha256=build['executable_sha256'],model=str(model))
    env, tools = tool_environment()
    env['OA_CODEX_TURNS']='2' if args.follow_up else '1'
    with tempfile.TemporaryDirectory(prefix='oa-ident-',dir='/private/tmp') as tmp:
        root = Path(tmp)
        profile = root/'node'
        (root/'client').mkdir(mode=0o700)

        def operator(*args):
            return json.loads(subprocess.check_output([node,'--control',profile,*args],timeout=15))

        def phase(stage, expected):
            harness='owned_identity_test.dart'
            result = subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics',
                'test','--no-pub','--reporter','expanded',*(['--dart-define=ORANGE_CODEX_PREVIEW=true'] if args.codex else []),'acceptance/'+harness],
                cwd=APP,env=dict(env,OA_CHECK_ROOT=tmp,OA_CHECK_BRIDGE=str(bridge),
                                 OA_CHECK_PHASE=stage,OA_CHECK_ENDPOINT=hello['endpoint']),
                capture_output=True,text=True,timeout=300)
            lines = [s for s in result.stdout.splitlines() if s.startswith('CHECK_')]
            if result.returncode:
                for s in result.stdout.splitlines():
                    if any(m in s for m in (harness+':', 'Expected:', 'Actual:', 'Error:', 'timeout', 'failed')):
                        print(s[:140], flush=True)
                raise RuntimeError('check failed: '+stage)
            assert len(lines)==1 and lines[0].startswith(expected+' ')
            assert '+1: All tests passed!' in result.stdout
            print(lines[0], flush=True)

        if args.codex:
            with pool['running'](node,profile,cfg) as hello:
                phase('codex','CHECK_CODEX_DEVICE')
            count=2 if args.follow_up else 1
            with sqlite3.connect((profile/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert db.execute('SELECT state,answer IS NOT NULL FROM tasks').fetchall()==[('completed',1)]*count
            print(f'CHECK_CODEX_TASKS peer=loopback approved={count} submitted={count} replay=denied')
            return

        if args.receipts:
            with pool['running'](node,profile,cfg) as hello:
                phase('answer','CHECK_ANSWER')
            phase('missed','CHECK_MISSED')
            with pool['running'](node,profile,cfg,reopen=True) as resumed:
                assert resumed['device']==hello['device'] and resumed['endpoint']==hello['endpoint']
                phase('hidden','CHECK_HIDDEN')
                with sqlite3.connect((profile/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute('SELECT state,answer IS NOT NULL FROM tasks').fetchall()==[('completed',1)]
                phase('erase','CHECK_ERASE')
                assert not operator('status')['peers']
            with sqlite3.connect((profile/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert db.execute('SELECT state,answer FROM tasks').fetchall()==[('deleted',None)]
            with sqlite3.connect((profile/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert db.execute('SELECT state FROM grants').fetchall()==[('released',)]
            with sqlite3.connect((root/'client/personal-jobs.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert db.execute('SELECT count(*) FROM owned_tasks').fetchone()==(0,)
                assert db.execute('SELECT state,secret FROM owned_peers').fetchall()==[('revoked','')]
            print('CHECK_RECEIPTS clients=4 grants=1 remoteTasks=1 remainingAnswers=0 activePeers=0')
            return

        with pool['running'](node,profile,cfg) as hello:
            phase('pair','CHECK_PAIRED')
            assert len(operator('status')['peers'])==1
        phase('offline','CHECK_OFFLINE')
        with pool['running'](node,profile,cfg,reopen=True) as current:
            assert current['device']==hello['device'] and current['endpoint']==hello['endpoint']
            assert len(operator('status')['peers'])==1
            phase('return','CHECK_RECOVERY')
            assert not operator('status')['peers']
            assert operator('pair')['file']=='pair.json'
            phase('pair','CHECK_PAIRED')
            with sqlite3.connect((root/'client/personal-jobs.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                (peer,),=db.execute("SELECT peer FROM owned_peers WHERE state='ready'").fetchall()
            assert operator('revoke',peer)['revoked']==peer
            phase('denied','CHECK_DENIED')
            assert not operator('status')['peers']
        with sqlite3.connect((root/'client/personal-jobs.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute("SELECT count(*) FROM owned_peers WHERE state='revoked' AND secret=''").fetchone()==(2,)
            assert db.execute('SELECT count(*) FROM owned_tasks').fetchone()==(0,)
        with sqlite3.connect((profile/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute('SELECT count(*) FROM tasks').fetchone()==(0,)
        print('CHECK_CLEAN credentials=0 tasks=0 loopback=true')


if __name__=='__main__':
    main()
