"""Isolated Codex queue acceptance: local CPU and an approved Linux GPU via SSH loopback."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import sys
import tempfile

from environment import APP,ROOT,tool_environment

# Both sides are loopback only. No installation, persistent pairing or changes
# to the user's node. The private credentials never enter the printed receipt.
REMOTE=r"""
import os,sys,signal,json,hashlib,subprocess,tempfile,sqlite3,select
from urllib.parse import urlsplit
from pathlib import Path
os.umask(0o077)
size,digest,model=sys.argv[1:4]
digest_pair=sys.argv[4:]==["digest-pair"]
count=2 if digest_pair else int(sys.argv[4]) if len(sys.argv)==5 else 1
assert count in (1,2,3,6)
assert 0<int(size)<=268435456
home=Path.home()/'.local/share/orange-personal'
def idle():
    previous=json.loads(subprocess.check_output([home/'node','--control',home/'state','status'],timeout=8))
    free=subprocess.check_output(['nvidia-smi','--query-gpu=memory.free','--format=csv,noheader,nounits'],text=True,timeout=8)
    assert not previous['paused'] and not previous['quarantined'] and not previous.get('active') and int(free.splitlines()[0])>=10500
    return previous['device'],previous['peers']
prior=idle()
cfg=json.loads((home/'config.json').read_bytes())
cfg.update(bind='127.0.0.1:0',allow_private_lan=False,model_id='qwen3.5-9b',model='/var/snap/ollama/common/models/blobs/sha256-'+model)
cfg['nvidia']['min_free_mib']=max(10500,cfg['nvidia']['min_free_mib'])
with tempfile.TemporaryDirectory(prefix='oa-queue-',dir='/tmp') as name:
    root=Path(name)
    print('ready',flush=True)
    data=sys.stdin.buffer.read(int(size))
    assert len(data)==int(size) and hashlib.sha256(data).hexdigest()==digest
    program=root/'node'
    program.write_bytes(data)
    program.chmod(0o700)
    del data
    config=root/'config.json'
    config.write_text(json.dumps(cfg))
    assert idle()==prior
    with subprocess.Popen([program,config,root,'--pair'],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE) as p:
        try:
            assert select.select([p.stdout],[],[],65)[0]
            info=json.loads(p.stdout.readline())
            offer=json.loads((root/'pair.json').read_bytes())
            assert info['device']==offer['device'] and offer['model_sha256']==model
            assert urlsplit(offer['endpoint']).hostname=='127.0.0.1'
            print(json.dumps(offer),flush=True)
            if not select.select([sys.stdin],[],[],390)[0] or sys.stdin.buffer.readline(12)!=b'finish\n':
                with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    print('REMOTE_TASKS',db.execute('SELECT count(*) FROM tasks').fetchone()[0],file=sys.stderr)
                    if count==2 and not digest_pair:
                        print('REMOTE_PLANS',db.execute('SELECT state,completed,total FROM scheduled_runs').fetchall(),file=sys.stderr)
                raise RuntimeError('Trial ended before receipt')
        finally:
            if p.poll() is None:p.send_signal(signal.SIGINT)
            try:p.wait(timeout=55)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait(timeout=5)
                raise
        assert p.returncode==0
    with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        if count==2 and not digest_pair:
            assert db.execute('SELECT count(*) FROM tasks').fetchone()==(0,)
            assert db.execute('SELECT state,completed,total,plan,answer,lease FROM scheduled_runs').fetchall()==[('deleted',2,2,None,None,None)]
            assert db.execute('SELECT count(*) FROM peers WHERE revoked=0').fetchone()==(0,)
        else:
            assert db.execute('SELECT state,answer FROM tasks').fetchall()==[('deleted',None)]*count
    with sqlite3.connect((root/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT state FROM slots').fetchall()==[('idle',)]
        assert db.execute('SELECT state FROM grants').fetchall()==[('released',)]*count
    receipt=json.loads((root/'engine/process.json').read_bytes())
    assert receipt['model_sha256']==model and receipt['phase']=='stopped' and receipt['cpu_only'] is False
assert idle()==prior
print(f'GPU_QUEUE 9B=true tasks={count} slot=idle grant=released peers=unchanged scratch=removed',flush=True)
"""

def main():
    parser=argparse.ArgumentParser()
    for name in ['node','socket']:
        parser.add_argument('--'+name,type=Path,required=True)
    for name in ('runtime','model-host'):
        parser.add_argument('--'+name,type=Path,help='Only used by the separate dual-model fixture')
    parser.add_argument('--host',required=True)
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--linked-goal',action='store_true',help='One isolated chat goal, two approved steps on the same 9B device')
    parser.add_argument('--check-delivery',action='store_true',help='Require a structured sales record and verify the receipt after reopening')
    parser.add_argument('--claim',type=Path,help='Fresh no-replay marker required for --linked-goal, --source-repair or --from-studio')
    mode.add_argument('--source-repair',action='store_true',help='Two source files, one approved Codex turn and a fresh client for verification')
    mode.add_argument('--batch',action='store_true',help='Recover a two-file device repair on 9B, without write permission')
    mode.add_argument('--routing',action='store_true',help='Check native text privacy fences and one 9B-only recommendation')
    parser.add_argument('--route-recovery', action='store_true',
                        help='With --routing and a fresh --claim, remove only the test tunnel between desktop sessions')
    parser.add_argument('--from-studio',action='store_true',help='Exercise an origin-bound mission with one-use dispatch tracking')
    mode.add_argument('--mission',action='store_true',help='Three approved 9B-only text assignments with read-only recovery')
    mode.add_argument('--plan',action='store_true',help='One 9B-only proposal, no local inference or delegated execution')
    mode.add_argument('--repair',action='store_true',help='Use only two synthetic Dart statements in a temporary project')
    parser.add_argument('--node-sha256',required=True)
    parser.add_argument('--orange-bridge',type=Path, help='Check the default Orange engine with the matching project runner')
    parser.add_argument('--orange-runner',type=Path)
    args=parser.parse_args()
    if args.route_recovery and not args.routing:
        parser.error('--route-recovery requires --routing')
    if (args.orange_bridge or args.orange_runner) and not (args.source_repair and args.orange_bridge and args.orange_runner):
        parser.error('Packaged Orange checks require both programs and --source-repair')
    packaged=args.orange_bridge is not None
    if packaged:
        args.orange_bridge=args.orange_bridge.resolve(strict=True)
        args.orange_runner=args.orange_runner.resolve(strict=True)
    if args.from_studio and not args.mission:
        parser.error('--from-studio requires --mission')
    if args.check_delivery and not args.linked_goal:
        parser.error('--check-delivery requires --linked-goal')
    device_only=args.source_repair or args.batch or args.plan or args.mission or args.repair or args.routing or args.linked_goal
    if (args.linked_goal or args.source_repair or args.from_studio or args.route_recovery) and (args.claim is None or args.claim.exists() or args.claim.is_symlink()):
        parser.error('A fresh --claim path is required. Never resubmit a marked execution.')
    if not device_only and not (args.runtime and args.model_host):
        parser.error('Choose --batch, --routing, --mission, --plan or --repair for an isolated 9B-only run or explicitly supply both local fixture paths')
    if not (__debug__ and (packaged or os.getenv('ORANGE_CODEX_BIN')) and re.fullmatch('[a-z0-9_-]+@[A-Za-z0-9.-]+',args.host)
            and args.socket.is_socket() and args.socket.stat().st_uid==os.getuid()):
        parser.error('Need a pinned engine and an authorized private SSH socket')
    os.umask(0o077)
    # Catch stale native hooks before starting an isolated GPU node.
    subprocess.run([sys.executable,'-B',ROOT/'scripts/model-bundle-fingerprint.py','--hook-input'],
                   stdout=subprocess.DEVNULL,check=True)
    args.references=args.gateway=False
    lab=runpy.run_path(str(ROOT/'scripts/check-ubuntu-relay.py'))
    ssh=['ssh','-F','/dev/null','-S',str(args.socket),'-T','-oBatchMode=yes','-oStrictHostKeyChecking=yes','-oForwardAgent=no']
    subprocess.run([*ssh,'-O','check',args.host],check=True,timeout=6)
    binary=args.node.read_bytes()
    assert binary.startswith(b'\x7fELF') and hashlib.sha256(binary).hexdigest()==args.node_sha256
    count=2 if args.linked_goal else 3 if args.mission or args.batch else 1
    if args.linked_goal or args.source_repair or args.from_studio or args.route_recovery:
        ssh.append('-oProxyCommand=false')
    program=shlex.join(['python3','-IBu','-c',REMOTE,str(len(binary)),args.node_sha256,lab['NINE'],str(count)])
    def test(root,_args):
        env,tools=tool_environment()
        env.update(ORANGE_TEST_QUEUE='1',ORANGE_QUEUE_CODEX='0' if packaged else '1',ORANGE_OWNED_FIXTURE=str(root),
                   ORANGE_OWNED_BRIDGE=str((args.orange_bridge or ROOT/'target/debug/liborange_desktop_bridge.dylib').resolve(strict=True)))
        if args.source_repair:
            import source_repair_fixture as fixture
            env['OA_SOURCE_ENGINE']='orange' if packaged else 'codex'
            original=fixture.prepare(root,env,bridge=args.orange_bridge,runner=args.orange_runner)
        if args.batch:
            env.update(ORANGE_BATCH_RUNNER=str((ROOT/'target/debug/examples/orange-project').resolve(strict=True)),
                       ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve(strict=True)))
        if args.repair:
            scope=runpy.run_path(str(ROOT/'scripts/check-scope.py'))
            repo=root/'repo'
            (root/'home').mkdir(mode=0o700)
            scope['setup'](repo)
            # The only production lines eligible for the remote repair are
            # synthetic one-line fixtures; never copy a live project into them.
            lib=repo/'apps/desktop/lib'
            (lib/'owned_task_status.dart').write_text("String taskStateLabel(String s) => s == 'unconfirmed' ? '未记录' : s;\n")
            (lib/'run_phase.dart').write_text("String phaseLabel(String s) => s == 'recovery_required' ? '未记录' : '已完成';\n")
            initial=scope['snapshot'](repo)
            for name in ('OA_REVIEW_DIR','OA_MEMORY_CASE','OA_UNCERTAIN_CASE','OA_PAUSE_LABELS'):
                env.pop(name,None)
            env.update(OA_DESK_ROOT=str(root),OA_SCOPE_CASE='1',OA_REPAIR_DEVICE='1',OA_CODEX_DEVICE_REPAIR='1',
                       OA_DESK_BRIDGE=env['ORANGE_OWNED_BRIDGE'],OA_REMOTE_MODEL=lab['NINE'],OA_LIVE_LOOKUP='0',
                       OA_RECOVER_REPAIR='0',OA_CHAIN='0',OA_NATURAL_LOOKUP='0',
                       OA_SYMBOL_HELPER=str((ROOT/'target/debug/examples/orange-project').resolve(strict=True)),
                       ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve(strict=True)))
        with subprocess.Popen([*ssh,args.host,program],stdin=subprocess.PIPE,stdout=subprocess.PIPE) as remote:
            def receive():
                return lab['receive'](remote,85).strip()
            try:
                assert receive()==b'ready'
                remote.stdin.write(binary)
                remote.stdin.flush()
                offer=json.loads(receive())
                assert offer['model_sha256']==lab['NINE']
                from urllib.parse import urlsplit
                url=urlsplit(offer['endpoint'])
                assert url.hostname=='127.0.0.1' and url.scheme=='https' and url.port>=1024
                (root/'pair.json').write_text(json.dumps(offer))
                if args.route_recovery:
                    # Only the disposable data tunnel is cycled. The SSH control
                    # connection and the user's running node remain untouched.
                    def observe(phase, expected):
                        result = subprocess.run([
                            tools['flutter'], '--no-version-check', '--suppress-analytics', 'test',
                            '--no-pub', '--reporter', 'expanded', '--dart-define=ORANGE_CODEX_PREVIEW=true',
                            'acceptance/device_routing_test.dart'],
                            cwd=APP, env=dict(env, OA_ROUTE_PHASE=phase),
                            timeout=100, capture_output=True, text=True)
                        if result.returncode or expected not in result.stdout or 'All tests passed!' not in result.stdout:
                            for line in result.stdout.splitlines():
                                if any(s in line for s in ('DEVICE_FAILURE', 'Expected:', 'Actual:', 'device_routing_test.dart:', 'Error:')):
                                    print(line[:180])
                            raise RuntimeError('Read-only route check failed: '+phase)
                        print(expected, flush=True)
                    with lab['tunnel'](ssh,args.host,'-L',url.port,url.port):
                        observe('pair', 'ROUTE_SAVED pinned=9B sent=0')
                    observe('offline', 'ROUTE_OFFLINE pinned=true draft=true queued=0 fallback=0')
                    with args.claim.open('x') as marker:
                        json.dump(dict(node=args.node_sha256,model=lab['NINE'],tasks=1,
                            bridge=hashlib.sha256(Path(env['ORANGE_OWNED_BRIDGE']).read_bytes()).hexdigest(),
                            route_recovery=True),marker)
                        marker.flush()
                        os.fsync(marker.fileno())
                    env['OA_ROUTE_PHASE']='recover'
                else:
                    env.pop('OA_ROUTE_PHASE', None)
                with lab['tunnel'](ssh,args.host,'-L',url.port,url.port):
                    suite=['acceptance/project_desk_test.dart','--name','bounded Flutter scope'] if args.repair else ['acceptance/studio_device_test.dart']
                    if args.linked_goal:
                        suite=['acceptance/owned_runs_test.dart']
                        env.update(ORANGE_RUN_ROOT=str(root),ORANGE_RUN_STAGE='transfer',ORANGE_RUN_DELIVERY='1' if args.check_delivery else '0',
                                   ORANGE_RUN_DEVICE=offer['device'],ORANGE_RUN_ENDPOINT=offer['endpoint'],
                                   ORANGE_RUN_MODEL=lab['NINE'],ORANGE_RUN_BACKEND='nvidia-llama.cpp',
                                   ORANGE_RUN_BRIDGE=env['ORANGE_OWNED_BRIDGE'])
                        with args.claim.open('x') as marker:
                            json.dump(dict(node=args.node_sha256,model=lab['NINE'],plans=1,steps=2,delivery=args.check_delivery),marker)
                    if args.plan:
                        suite=['acceptance/mission_device_test.dart']
                    if args.mission:
                        suite=['acceptance/mission_execution_test.dart']
                        env['ORANGE_MISSION_STUDIO']='1' if args.from_studio else '0'
                        if args.from_studio:
                            with args.claim.open('x') as marker:
                                json.dump(dict(node=args.node_sha256,model=lab['NINE'],tasks=count,budget=384,studio=True),marker)
                    if args.routing:
                        suite=['acceptance/device_routing_test.dart']
                    if args.batch:
                        suite=['acceptance/codex_device_batch_test.dart']
                    if args.source_repair:
                        suite=['acceptance/source_device_test.dart']
                        with args.claim.open('x') as marker:
                            evidence=dict(node=args.node_sha256,model=lab['NINE'],tasks=1,files=2,engine=env['OA_SOURCE_ENGINE'])
                            if packaged:
                                evidence.update(bridge=hashlib.sha256(args.orange_bridge.read_bytes()).hexdigest(),
                                                runner=hashlib.sha256(args.orange_runner.read_bytes()).hexdigest())
                            json.dump(evidence,marker)
                            marker.flush()
                            os.fsync(marker.fileno())
                    phases=('start','resume') if args.batch or args.linked_goal or args.source_repair else ('single',)
                    for phase in phases:
                        if args.linked_goal:
                            env.update(ORANGE_RUN_STAGE='transfer' if phase=='start' else 'linked-reopen',ORANGE_RUN_REOPEN='1')
                        result=subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test',
                            '--no-pub','--reporter','expanded','--dart-define=ORANGE_CODEX_PREVIEW=true',*suite],
                            cwd=APP,env=dict(env,OA_BATCH_PHASE=phase),timeout=320,capture_output=True,text=True)
                        expected='DEVICE_REPAIR previews=2 submissions=1 codex=true' if args.repair else 'STUDIO_QUEUE dual=true independent=true parallel=true replay=false codex=true'
                        if args.linked_goal:
                            expected=('DEVICE_DRAFT answerVerified=true permissionReset=true executed=false backgroundCleared=true' if phase=='start' else
                                      'DEVICE_LINK recovered=1 steps=2 reissued=0 source_deleted=denied revoked=true')
                        if args.source_repair:
                            expected=('SOURCE_DEVICE confirmed=1 stale=denied duplicate=denied writes=0' if phase=='start' else
                                      f'SOURCE_DEVICE recovered=1 codex={"false" if packaged else "true"} submissions=1 files=2 tests=3 replay=denied unapproved=denied rollback=true')
                            assert fixture.snapshot(root)==original
                        if args.plan:
                            expected='DEVICE_PLAN previews=2 submissions=1 missions=0 replay=denied private=denied'
                        if args.mission:
                            expected='DEVICE_MISSION submissions=3 restart=true merge=accepted replay=denied private_inputs=isolated'
                        if args.routing:
                            expected='DEVICE_ROUTING recommended=9B blocked=10 sent=1 revoked=true'
                        if args.batch:
                            expected=('BATCH_DEVICE held=1 cancelled=denied changed_file=denied' if phase=='start' else
                                      'BATCH_DEVICE recovered=1 submissions=3 retained=1 revised=1 passed=4 failed=0 unapproved=denied writes=0')
                        if result.returncode or expected not in result.stdout or 'All tests passed!' not in result.stdout:
                            for line in (result.stdout+'\n'+result.stderr).splitlines():
                                if args.linked_goal and ('owned_runs_test.dart:' in line or 'timed out' in line):
                                    print(line[:180])
                                if line.startswith('Bad state: Model bundle fingerprint verification failed'):
                                    print('Native bundle does not match the current Runtime pin.')
                                if any(s in line for s in ['SOURCE_DEVICE ', 'source_device_test.dart:', 'BATCH_DEVICE ', 'codex_device_batch_test.dart:', 'DEVICE_FAILURE ', 'DEVICE_STEP ', 'BridgeError', 'mission_execution_test.dart:', 'Timeout ','acceptance/studio_device_test.dart ','project_desk_test.dart:', 'Missing ', 'Error:','EXCEPTION','Expected:','Actual:','未确认','未完成','未通过']):
                                    print(line[:180])
                            if args.source_repair and phase=='resume' and 'SOURCE_DEVICE cleanup=terminal' in result.stdout:
                                remote.stdin.write(b'finish\n')
                                remote.stdin.flush()
                                receipt=receive()
                                assert receipt==b'GPU_QUEUE 9B=true tasks=1 slot=idle grant=released peers=unchanged scratch=removed'
                                print(receipt.decode(),flush=True)
                            raise RuntimeError('Isolated GPU turn not verified')
                        if args.route_recovery:
                            for observed in ('ROUTE_BUSY original=true recommended=0',
                                             'ROUTE_RESTORED peer=same model=9B tasks=1'):
                                assert observed in result.stdout
                                print(observed,flush=True)
                        if args.from_studio:
                            check='STUDIO_DEVICE_MISSION assign=explicit stale=denied archive=paused budget=384 accepted=true delete=hidden'
                            assert check in result.stdout
                            print(check,flush=True)
                        if args.check_delivery and phase=='resume':
                            check='DELIVERY json=passed fields=2 extra_calls=0'
                            assert check in result.stdout
                            print(check,flush=True)
                        if args.repair:
                            assert 'SCOPE_UI baseline=1/3 candidate=3/3' in result.stdout
                            assert scope['snapshot'](repo)==initial
                            print('SCOPE_UI baseline=1/3 candidate=3/3 restored=true',flush=True)
                        if args.plan:
                            expected,=[s for s in result.stdout.splitlines() if s.startswith(expected+' steps=')]
                            assert re.fullmatch('DEVICE_PLAN previews=2 submissions=1 missions=0 replay=denied private=denied steps=[3-9]',expected)
                        print(expected,flush=True)
                remote.stdin.write(b'finish\n')
                remote.stdin.flush()
                receipt=receive()
                assert receipt==f'GPU_QUEUE 9B=true tasks={count} slot=idle grant=released peers=unchanged scratch=removed'.encode()
                print(receipt.decode(),flush=True)
            finally:
                remote.stdin.close()
                assert remote.wait(timeout=70)==0
    prefix='oa-source-repair-' if args.source_repair else 'oa-run-ui-' if args.linked_goal else 'oa-chat-test-' if args.batch else 'oa-desk-case-' if args.repair else 'oa-own-'
    with tempfile.TemporaryDirectory(prefix=prefix,dir='/private/tmp') as folder:
        if args.batch:
            runpy.run_path(str(ROOT/'scripts/codex_recheck.py'))['batch'](Path(folder),lambda:test(Path(folder),args))
        elif device_only:
            test(Path(folder),args)
        else:
            runpy.run_path(str(ROOT/'scripts/check-chat.py'))['local'](Path(folder),args,run_case=test)

if __name__=='__main__':
    main()
