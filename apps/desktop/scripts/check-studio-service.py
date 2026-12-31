"""One isolated 9B handoff. Do not submit again when an outcome is unclear."""
import argparse
import hashlib
import json
import os
import re
import runpy
import shlex
import subprocess as sp
import tempfile
import time
from pathlib import Path
from urllib.parse import urlsplit

from daemon_recovery import local_service
from environment import APP, ROOT, tool_environment


def sha(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def ui(root, env, tools, phase):
    if phase in ('submit', 'reopen'):
        cmd = [tools['flutter'], '--no-version-check', '--suppress-analytics',
               'test', '--no-pub', '--reporter', 'expanded', 'acceptance/linked_service_test.dart']
        expected = f'LINKED_SERVICE {phase} verified'
    else:
        cmd = [tools['dart'], '--packages=.dart_tool/package_config.json',
               'acceptance/daemon_recovery.dart', phase]
        expected = {'probe':'DAEMON profile=fresh', 'pair':'DAEMON paired=temporary',
                    'mission-cleanup':'DAEMON mission receipts removed revoked=true',
                    'branch-cleanup':'DAEMON mission receipts removed revoked=true',
                    'chat-cleanup':'DAEMON mission receipts removed revoked=true',
                    'digest-cleanup':'DAEMON digests=2 deleted=true revoked=true',
                    'cleanup':'DAEMON done=1 cross_project_hits=0 stale_citation=denied revoked=true'}[phase]
    finished = sp.run(cmd, env=dict(env, ORANGE_LINK_CASE=phase), cwd=APP, timeout=125,
                      text=True, capture_output=True)
    if finished.returncode or expected not in finished.stdout:
        for line in (finished.stdout+'\n'+finished.stderr).splitlines():
            # No raw service replies, pairing secrets, paths or generated text.
            for marker in re.findall(r'LINK_WAIT [a-zA-Z_ ]{1,48}|linked_service_test\.dart:\d+|Daemon check failed at [a-zA-Z_ ]+',line):
                print(marker, flush=True)
        raise RuntimeError('Failed '+phase)
    print(expected, flush=True)


def check(root, env, tools, inputs, claim):
    binary = ROOT/'target/debug/orange-agentd'
    service = root/'client'
    ui(root,env,tools,'pair')
    with local_service(binary, service) as (instance, call):
        call('suspend')
        assert call('status')['suspended'] and not call('status')['jobs']
        with claim.open('x') as stream:
            json.dump(inputs,stream)
            stream.flush()
            os.fsync(stream.fileno())
        ui(root,env,tools,'submit')
        # The desktop has exited. No inference was allowed while it was open.
        row, = call('status')['jobs']
        assert row['phase']=='queued' and row['model']==inputs['model'] and row['device']
        assert row['limit']==256 and not row['codex']
        job=row['id']
        (root/'job').write_text(job)
        call('control',job=job,action='prioritize')
        call('resume')
        deadline=time.monotonic()+95
        while True:
            row,=call('status')['jobs']
            assert row['id']==job
            if row['phase']=='done':
                break
            if row['phase'] not in ('queued','running') or time.monotonic()>deadline:
                raise RuntimeError('Task unconfirmed. Inspect the original receipt, never resubmit.')
            time.sleep(0.5)
        print('DAEMON completed_without_desktop=1 output_limit=256',flush=True)
    with local_service(binary, service) as (fresh, call):
        assert instance!=fresh
        ui(root,env,tools,'reopen')
        row,=call('status')['jobs']
        assert row['id']==job and row['phase']=='done'
    ui(root,env,tools,'cleanup')


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--host',required=True)
    choice=parser.add_mutually_exclusive_group()
    choice.add_argument('--assistant',action='store_true',help='One isolated 9B project assistant tool plan')
    choice.add_argument('--long-reply',action='store_true',help='Three approved foreground turns in an isolated 9B chat')
    choice.add_argument('--recall',action='store_true',help='One explicitly reviewed synthetic user declaration, isolated profile')
    choice.add_argument('--mission', action='store_true', help='Three individually authorized 9B text steps on a temporary profile')
    parser.add_argument('--branch-plan',action='store_true',help='With --mission, check three separate branches and their review')
    choice.add_argument('--digests',action='store_true',help='Two different reviewed files, two timed 9B jobs and three independent service instances')
    for arg in ('socket','node','claim'):
        parser.add_argument('--'+arg,required=True,type=Path)
    parser.add_argument('--node-sha256',required=True)
    parser.add_argument('--bridge',type=Path)
    parser.add_argument('--daemon',type=Path)
    args=parser.parse_args()
    if args.branch_plan and not args.mission:parser.error('--branch-plan requires --mission')
    if (args.bridge or args.daemon) and not (args.bridge and args.daemon and (args.digests or args.mission)):
        parser.error('The digest trial needs a matching bridge and daemon')
    if not __debug__ or args.claim.exists() or args.claim.is_symlink():
        raise SystemExit('This trial requires assertions and a fresh claim. Do not replay a marked trial.')
    os.umask(0o077)
    assert re.fullmatch('[a-z0-9_-]+@[A-Za-z0-9.-]+',args.host)
    assert args.socket.is_socket() and args.socket.stat().st_uid==os.getuid()
    env,tools=tool_environment()
    lab=runpy.run_path(str(ROOT/'scripts/check-ubuntu-relay.py'))
    remote=runpy.run_path(str(ROOT/'scripts/check-ubuntu-queue.py'))['REMOTE']
    bridge=(args.bridge or ROOT/'target/debug/liborange_desktop_bridge.dylib').resolve(strict=True)
    daemon=(args.daemon or ROOT/'target/debug/orange-agentd').resolve(strict=True)
    node=args.node.read_bytes()
    assert node.startswith(b'\x7fELF') and hashlib.sha256(node).hexdigest()==args.node_sha256
    inputs=dict(node=args.node_sha256,model=lab['NINE'],daemon=sha(daemon),
                bridge=sha(bridge),driver=sha(APP/'acceptance/linked_service_test.dart'),calls=1)
    if args.long_reply:
        inputs.update(driver=sha(APP/'acceptance/long_reply_test.dart'),calls=3)
    if args.assistant:
        inputs.update(driver=sha(APP/'acceptance/assistant_device_test.dart'),calls=1)
    if args.recall:
        inputs.update(driver=sha(APP/'acceptance/device_recall_test.dart'))
    if args.mission:
        inputs.update(driver=sha(ROOT/'scripts/check-device-mission.py'), calls=6 if args.branch_plan else 3)
    if args.digests:
        inputs.update(driver=sha(APP/'acceptance/digest_service_test.dart'),calls=2,
                      fixture=sha(ROOT/'scripts/check-digests.py'))
    ssh=['ssh','-F','/dev/null','-S',str(args.socket),'-T','-oBatchMode=yes','-oProxyCommand=false',
         '-oStrictHostKeyChecking=yes','-oForwardAgent=no']
    sp.run([*ssh,'-O','check',args.host],check=True,timeout=8)
    command=shlex.join(['python3','-IBu','-c',remote,str(len(node)),inputs['node'],inputs['model'],'digest-pair' if args.digests else str(inputs['calls'])])
    with tempfile.TemporaryDirectory(prefix='oa-goal-',dir='/private/tmp') as temp:
        root=Path(temp)
        env.update(ORANGE_OWNED_FIXTURE=temp,ORANGE_OWNED_BRIDGE=str(bridge))
        ui(root,env,tools,'probe')
        with sp.Popen([*ssh,args.host,command],stdin=sp.PIPE,stdout=sp.PIPE) as p:
            try:
                assert lab['receive'](p,40).strip()==b'ready'
                p.stdin.write(node)
                p.stdin.flush()
                offer=json.loads(lab['receive'](p,85))
                url=urlsplit(offer['endpoint'])
                assert url.scheme=='https' and url.hostname=='127.0.0.1' and 1024<=url.port<65536
                assert offer['model_sha256']==inputs['model']
                (root/'pair.json').write_text(json.dumps(offer))
                deferred=None
                with lab['tunnel'](ssh,args.host,'-L',url.port,url.port):
                    if args.assistant or args.long_reply:
                        ui(root,env,tools,'pair')
                        with args.claim.open('x') as stream:
                            json.dump(inputs,stream)
                            stream.flush()
                            os.fsync(stream.fileno())
                        try:
                            result=sp.run([tools['flutter'],'--no-version-check','--suppress-analytics',
                                'test','--no-pub','--reporter','expanded',
                                'acceptance/assistant_device_test.dart' if args.assistant else 'acceptance/long_reply_test.dart'],
                                env=dict(env,**{'OA_ASSISTANT' if args.assistant else 'OA_LONG_REPLY':'approved'}),cwd=APP,timeout=340)
                            if result.returncode:
                                deferred=RuntimeError('Unconfirmed foreground trial; do not replay this claim')
                        finally:
                            ui(root,env,tools,'chat-cleanup')
                    elif args.recall:
                        ui(root,env,tools,'pair')
                        with args.claim.open('x') as stream:
                            json.dump(inputs,stream)
                            stream.flush()
                            os.fsync(stream.fileno())
                        try:
                            result=sp.run([tools['flutter'],'--no-version-check','--suppress-analytics',
                                'test','--no-pub','--reporter','expanded','acceptance/device_recall_test.dart'],
                                env=dict(env,OA_RECALL_DEVICE='approved'),cwd=APP,timeout=210,text=True,capture_output=True)
                            marker='RECALL 9B approved=1 answer=true source=verified generic=denied unlinked=denied revoked=denied'
                            if result.returncode or marker not in result.stdout:
                                lines=re.findall(r'device_recall_test\.dart:\d+',result.stdout+result.stderr)
                                deferred=RuntimeError('Recall trial unconfirmed, no resubmission '+','.join(lines[:6]))
                            else:
                                print(marker,flush=True)
                        finally:
                            ui(root,env,tools,'mission-cleanup')
                    elif args.mission:
                        deferred=runpy.run_path(str(ROOT/'scripts/check-device-mission.py'))['verify_live'](root,env,tools,inputs,args.claim,ui,daemon)
                    elif args.digests:
                        deferred=runpy.run_path(str(ROOT/'scripts/check-digests.py'))['verify_live'](root,env,tools,inputs,args.claim,ui,daemon)
                    else:
                        check(root,env,tools,inputs,args.claim)
                p.stdin.write(b'finish\n')
                p.stdin.flush()
                final=lab['receive'](p,85).decode().strip()
                assert final==f'GPU_QUEUE 9B=true tasks={inputs["calls"]} slot=idle grant=released peers=unchanged scratch=removed'
                print(final,flush=True)
                if deferred is not None:raise deferred
            finally:
                p.stdin.close()
                result=p.wait(timeout=75)
            assert result==0


if __name__=='__main__':
    main()
