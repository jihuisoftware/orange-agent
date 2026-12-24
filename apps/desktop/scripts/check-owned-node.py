"""Two local processes and real 0.5B, using the pinned desktop API, no remote network."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import selectors
import signal
import sqlite3
import subprocess
import tempfile

ROOT=Path(__file__).resolve().parents[1]
MODEL='74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--node',type=Path,required=True)
    parser.add_argument('--runtime',type=Path,required=True)
    parser.add_argument('--flutter',action='store_true')
    parser.add_argument('--studio',action='store_true')
    parser.add_argument('--truncation',action='store_true',help='Run an extra intentionally capped question in the private Studio test')
    parser.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    parser.add_argument('--queue-model-host',type=Path,help='Run the workbench queue with a separate local 0.5B service')
    parser.add_argument('--queue-codex',action='store_true',help='Use the pinned local adapter for both queue turns')
    args=parser.parse_args()
    if args.queue_codex and (not args.queue_model_host or not os.getenv('ORANGE_CODEX_BIN')):
        parser.error('Pinned CLI and --queue-model-host are required')
    if args.queue_model_host and (not args.studio or args.truncation or args.flutter):
        parser.error('Use --queue-model-host together with --studio only')
    if args.truncation and not args.studio:parser.error('--truncation requires --studio')
    if not __debug__:raise RuntimeError('Assertions required')
    os.umask(0o077)
    pin=json.loads((ROOT/'config/owned-node.lock.json').read_bytes())
    assert hashlib.sha256((ROOT/pin['snapshot']).read_bytes()).hexdigest()==pin['sha256']
    runtime=args.runtime.resolve(strict=True)
    build=json.loads((runtime/'build.json').read_bytes())
    assert build['model_sha256']==MODEL and build['gpu_enabled'] is False
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-own-') as folder:
        root=Path(folder)
        cfg=root/'config.json'
        cfg.write_text(json.dumps(dict(bind='127.0.0.1:0',allow_private_lan=False,
            executable=str(runtime/'build/bin/llama-server'),executable_sha256=build['executable_sha256'],
            model=str(runtime/(MODEL+'.gguf')))))
        node=subprocess.Popen([args.node.resolve(strict=True),cfg,root,'--pair'],cwd=root,
                              stdout=subprocess.PIPE,env={'PATH':'/usr/bin:/bin'})
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(node.stdout,selectors.EVENT_READ)
                assert selector.select(12)
                hello=json.loads(node.stdout.readline())
            assert hello['endpoint'].startswith('https://127.0.0.1:')
            if args.flutter or args.studio:
                from environment import tool_environment,APP
                env,tools=tool_environment()
                env['ORANGE_TEST_TRUNCATION']='1' if args.truncation else '0'
                env.update(ORANGE_OWNED_FIXTURE=str(root),ORANGE_OWNED_BRIDGE=str(args.bridge.resolve(strict=True)))
                env['ORANGE_QUEUE_CODEX']='1' if args.queue_codex else '0'
                preview=['--dart-define=ORANGE_CODEX_PREVIEW=true'] if args.queue_codex else []
                def exercise_queue():
                    return subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test',
                    '--no-pub','--reporter','expanded',*preview,'acceptance/studio_device_test.dart' if args.studio else 'acceptance/owned_node_test.dart'],env=env,cwd=APP,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=480)
                if args.queue_model_host:
                    import runpy
                    env['ORANGE_TEST_QUEUE']='1'
                    profile=argparse.Namespace(runtime=runtime,model_host=args.queue_model_host,references=False,gateway=False)
                    results=[]
                    runpy.run_path(str(ROOT/'scripts/check-chat.py'))['local'](root,profile,run_case=lambda *_:results.append(exercise_queue()))
                    test,=results
                else:
                    test=exercise_queue()
                output=test.stdout
                if test.returncode:
                    if args.studio:print(output[-3000:])
                    print('\n'.join(line[:240] for line in output.splitlines() if 'Expected:' in line or 'Actual:' in line or 'Error:' in line or 'owned_node_test.dart:' in line or 'Timed out' in line))
                    test.check_returncode()
                if args.queue_model_host:
                    marker,=[l for l in output.splitlines() if 'STUDIO_QUEUE dual=true independent=true parallel=true replay=false' in l]
                    assert 'codex='+str(args.queue_codex).lower() in marker
                    print(marker)
                elif args.studio:
                    count=2 if args.truncation else 1
                    marker,=[l for l in output.splitlines() if f'STUDIO_DEVICE persisted=true inactive=true approved={count} draft=true preview=' in l]
                    if args.truncation:
                        cap='CAP_REACHED phase=failed draft=true partialCommitted=false'
                        assert cap in output
                        print(cap)
                    editor='EDITOR_CHECKPOINT restored=true sameDevice=true freshLocal=true revokedBlocked=true noReplay=true'
                    assert editor in output
                    print(editor)
                    print(marker)
                else:
                    assert 'OWNED_TEXT realBridge=true sourceChecked=true hidden=true removed=true revoked=true' in output
                    assert 'PAIRED_ROUTE limit=64 replayDenied=true deleted=true revoked=true' in output
                assert 'All tests passed!' in output
                proof=dict(passed=True,flutter_tester=True,actual_ui_approval=True,actual_bridge=True)
            else:
                output=subprocess.check_output([ROOT/'target/debug/examples/owned-node-acceptance',root],
                    cwd=root,timeout=185,env={'PATH':'/usr/bin:/bin'})
                proof=json.loads(output)
                assert proof['passed'] and proof['verified_text'] and proof['revoked']
        finally:
            if node.poll() is None:node.send_signal(signal.SIGINT)
            try:assert node.wait(35)==0
            except subprocess.TimeoutExpired:
                node.kill()
                node.wait()
                raise
        expected_tasks = 2 if args.truncation or args.flutter and not args.studio else 1
        with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute('SELECT count(*),count(answer) FROM tasks').fetchone()==(expected_tasks,0)
        assert json.loads((root/'engine/process.json').read_bytes())['phase']=='stopped'
        print(json.dumps(dict(**proof,single_machine=True,model=MODEL,protocol=pin['sha256'],stopped=True,task_count=expected_tasks)))


if __name__=='__main__':
    main()
