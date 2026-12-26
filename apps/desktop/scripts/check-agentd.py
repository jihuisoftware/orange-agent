"""Isolated one-host / multiple-process check with an authenticated private 0.5B model."""
import argparse
import json
import os
from pathlib import Path
import runpy
import select
import signal
import socket
import subprocess
import tempfile
import time

ROOT=Path(__file__).resolve().parents[1]

def check(root,args):
    profile=root/'client'
    session=profile/'agent.sock'
    profile.chmod(0o700)
    binary=args.daemon.resolve(strict=True)
    env={'PATH':'/usr/bin:/bin','HOME':str(root)}
    def start():
        p=subprocess.Popen([binary,'serve',profile,'--local','--delegation'],cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
        if not select.select([p.stdout],[],[],20)[0] or not p.stdout.readline().startswith(b'orange-agentd ready v1'):
            p.terminate()
            p.wait(timeout=12)
            raise RuntimeError('temporary host did not start: '+p.stderr.read().decode()[:100])
        assert session.is_socket() and session.stat().st_mode&0o777==0o600
        return p
    def call(op,*,role='client',error=None,**params):
        body=json.dumps(dict(instance=instance,command=dict(op=op,**params)))
        r=subprocess.run([binary,role,profile],input=body,env=env,text=True,cwd=root,capture_output=True,timeout=40)
        if role=='redeem':
            if error:
                assert r.returncode and not r.stdout
                return None
            assert not r.returncode
            return json.loads(r.stdout)
        assert r.returncode==0, r.stderr[:120]
        frame=json.loads(r.stdout)
        assert frame['error']==error,(op,frame['error'])
        return frame
    def stop(p):
        if p.poll() is None:
            p.send_signal(signal.SIGTERM)
            p.wait(timeout=12)
        assert not session.exists() and not (profile/'task.sock').exists()
    if not __debug__:raise ValueError('Assertions required')
    instance=None
    p=start()
    try:
        first=call('status')
        instance=first['instance']
        assert first['value']['jobs']==[]
        assert first['value']['local']=={'state':'attached','instance_id':None}
        call('wake_model',error='APPROVAL_INVALID')
        call('release_model',instance_id='foreign',error='APPROVAL_INVALID')
        other=subprocess.run([binary,'serve',profile],env=env,cwd=root,capture_output=True,timeout=14)
        assert other.returncode and b'HOST_BUSY' in other.stderr
        call('models',include_owned=True,error='OWNED_DISABLED')
        targets=call('models',include_owned=False)['value']
        model,=[m for m in targets if m['available']]
        call('suspend')
        def preview():
            return call('preview',target=model['target'],text='Reply only with the word Orange.',limit=128,codex=False)['value']
        discard=preview()
        call('discard',ticket=discard['ticket'])
        call('confirm',ticket=discard['ticket'],error='APPROVAL_INVALID')
        task=preview()
        job=call('confirm',ticket=task['ticket'])['value']['job']
        assert call('receipt',ticket=task['ticket'])['value']=={'job':job}
        assert call('receipt',ticket=discard['ticket'])['value']=={'job':None}
        call('confirm',ticket=task['ticket'],error='APPROVAL_INVALID')
        for action,phase in [('pause','paused'),('prioritize','paused'),('resume','queued')]:
            call('control',action=action,job=job)
            row,=call('status')['value']['jobs']
            assert row['phase']==phase and row['priority']==(action!='pause')
        print('AGENTD receipt=true pause_resume=true priority=true external_model_control=denied',flush=True)
        call('answer',job=job,error='RESULT_NOT_COMMITTED')
        status=call('status')['value']
        assert status['jobs'][0]['phase']=='queued'
        token=call('grant',job=job,may_cancel=False)['value']['ticket']
        assert call('redeem',role='redeem',ticket=token,action='status')=={'phase':'queued'}
        call('redeem',role='redeem',ticket=token,action='cancel',error='denied')
        call('status',role='redeem',error='denied')
        call('withdraw',job=job)
        call('redeem',role='redeem',ticket=token,action='status',error='denied')
        for op in ('shutdown','status','answer','confirm','models','grant'):
            with socket.socket(socket.AF_UNIX,socket.SOCK_STREAM) as guest:
                guest.settimeout(4)
                guest.connect(str(profile/'task.sock'))
                body=json.dumps(dict(op=op)).encode()
                guest.sendall(len(body).to_bytes(4,'big')+body)
                assert not guest.recv(1)
        call('resume')
        # Every client has exited. No timer, UI poll or dispatch command runs.
        time.sleep(5)
        result=call('changes',after=int(status['sequence']),wait_ms=0)['value']
        end=time.monotonic()+100
        while result['jobs'][0]['phase'] in ('queued','running') and time.monotonic()<end:
            result=call('changes',after=int(result['sequence']),wait_ms=2000)['value']
        assert len(result['jobs'])==1 and result['jobs'][0]['phase']=='done',result['jobs'][0]['issue']
        answer=call('answer',job=job)['value']['answer']
        assert 'orange' in answer.lower() and 'answer' not in result['jobs'][0]
        print('AGENTD independent=true single_owner=true rejected_replay=true delegated_status=true cancellation_denied=true withdrawal=true committed=1',flush=True)
        if args.flutter:
            from environment import APP, tool_environment
            env_test,tools=tool_environment()
            env_test.pop('CARGO_TARGET_DIR',None)
            env_test.update(OA_AGENTD_PROFILE=str(profile),OA_AGENTD_BRIDGE=str(args.flutter.resolve(strict=True)))
            subprocess.run([tools["flutter"],"--suppress-analytics","--no-version-check","test","--no-pub",
                            "--reporter","expanded","acceptance/daemon_client_test.dart"],
                           cwd=APP,env=env_test,timeout=520,check=True)
            assert len(call('status')['value']['jobs'])==1
        call('suspend')
        extra=call('confirm',ticket=preview()['ticket'])['value']['job']
        key=call('grant',job=extra,may_cancel=True)['value']['ticket']
        assert call('redeem',role='redeem',ticket=key,action='cancel')=={'requested':True}
        call('redeem',role='redeem',ticket=key,action='cancel',error='denied')
        assert any(row['id']==extra and row['phase']=='cancelled' for row in call('status')['value']['jobs'])
        print('AGENTD restricted_socket=true one_shot_cancel=true',flush=True)
        call('shutdown')
        assert p.wait(timeout=12)==0
    finally:stop(p)
    p=start()
    try:
        previous=instance
        instance=None
        second=call('status')
        assert second['instance']!=previous and len(second['value']['jobs'])==2
        instance=previous
        call('suspend',error='STALE_INSTANCE')
        instance=second['instance']
        assert call('receipt',ticket=task['ticket'])['value']=={'job':None}
        assert call('answer',job=job)['value']['answer']==answer
        assert not call('status')['value']['suspended']
        print('AGENTD restart=true stale_instance=denied new_inference=0 original_answer=true',flush=True)
    finally:stop(p)

if __name__=='__main__':
    parser=argparse.ArgumentParser()
    for name in ('daemon','model-host','runtime'):
        parser.add_argument('--'+name,required=True,type=Path)
    parser.add_argument('--flutter',type=Path,metavar='DESKTOP_BRIDGE')
    args=parser.parse_args()
    args.references=args.gateway=False
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-standalone-') as name:
        runpy.run_path(str(ROOT/'scripts/check-chat.py'))['local'](Path(name),args,run_case=check)
