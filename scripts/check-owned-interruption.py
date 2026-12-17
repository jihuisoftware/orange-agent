"""Real loopback inference interruption. Signals target only our disposable node."""
import argparse
from contextlib import closing
import fcntl
import json
import os
from pathlib import Path
import runpy
import secrets
import sqlite3
import subprocess
import tempfile
import time
import uuid

from local_test_model_memory import check_budget, weight_slot

fixture=runpy.run_path(str(Path(__file__).with_name('check-scheduled-node.py')))
running,pair,digest,wire=(fixture[name] for name in ('running','pair','digest','wire'))
MODEL=fixture['MODEL']
LONG='Write all integers from one to five hundred, in order, one per line. Do not skip any or use ellipses.'


def rows(path,sql):
    with closing(sqlite3.connect(path.as_uri()+'?mode=ro',uri=True,timeout=3)) as db:
        return db.execute(sql).fetchall()


def parent(pid):
    r=subprocess.run(['/bin/ps','-p',str(pid),'-o','ppid='],capture_output=True,timeout=4)
    if r.returncode==1 and not r.stdout.strip():
        return None
    r.check_returncode()
    return int(r.stdout)


def free(path):
    with path.open('rb') as f:
        try:
            fcntl.flock(f,fcntl.LOCK_EX|fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            return False


def record(root):
    path=root/'engine/process.json'
    return json.loads(path.read_bytes()) if path.is_file() else {}


def wait_until(observe,seconds):
    until=time.monotonic()+seconds
    while time.monotonic()<until:
        value=observe()
        if value:
            return value
        time.sleep(.025)
    raise TimeoutError('missing lifecycle evidence')


def health(exe,root):
    check=subprocess.check_output([exe,'--check-recovery',root,root/'config.json'],timeout=10)
    result=json.loads(check)
    assert set(result)=={'recovery'}
    return result['recovery']


def interrupt_live(root,node,interrupt,scheduled,dual):
    def running_model():
        r=record(root)
        if r.get('phase')!='ready':
            return None
        if scheduled and rows(root/'node.sqlite','SELECT state,completed FROM scheduled_runs')!=[('running',1)]:
            return None
        return r
    before=wait_until(running_model,130)
    model=before['pid']
    guard=parent(model)
    assert guard and guard!=node and parent(guard)==node
    assert before['cpu_only'] and before['model_sha256']==MODEL
    time.sleep(.18)
    assert record(root)==before and not free(root/'engine/engine.lease')
    assert (root/'engine/engine.sock').is_socket()
    assert rows(root/'broker.sqlite',"SELECT count(*) FROM grants WHERE state='running'")==[(1,)]
    if not scheduled:
        assert rows(root/'node.sqlite','SELECT state,answer FROM tasks')==[('running',None)]
    start=time.monotonic()
    interrupt(include_guard=dual)
    def joined():
        end=record(root)
        return (end.get('phase')==('ready' if dual else 'stopped') and end['instance_id']==before['instance_id']
                and end['pid']==model and parent(model) is None and parent(guard) is None
                and free(root/'engine/engine.lease') and free(root/'node.lock'))
    wait_until(joined,20)
    ms=int((time.monotonic()-start)*1000)
    if dual:
        assert (root/'engine/owner.json').is_file() and (root/'engine/api.key').is_file()
        print('DUAL_LOSS','scheduled' if scheduled else 'direct','exit_ms='+str(ms),
              'engineGone=true staleReceipt=true leaseFree=true',flush=True)
        return ms
    assert not (root/'engine/api.key').exists() and not (root/'engine/engine.sock').exists()
    print('OWNER_LOSS', 'scheduled' if scheduled else 'direct','cleanup_ms='+str(ms),
          'guardGone=true engineGone=true keyRemoved=true socketRemoved=true',flush=True)
    return ms


def question(offer,peer,text,limit):
    q=dict(id=str(uuid.uuid4()),device=offer['device'],peer=peer,purpose='answer-text-on-own-device',
           model_sha256=MODEL,text=text,max_tokens=limit,expires=int(time.time())+110)
    return dict(question=q,approval=digest(wire([offer['protocol'],q])))


def schedule(offer,peer):
    now=int(time.time())
    marker=str(10000+secrets.randbelow(90000))
    plan=dict(id=str(uuid.uuid4()),peer=peer,device=offer['device'],backend='cpu-llama.cpp',
              model_sha256=MODEL,purpose='scheduled-private-text',approve_by=now+110,
              start_at=now,deadline=now+600,steps=[
                  dict(text='Repeat this exact code and nothing else: '+marker,previous=False,
                       required=marker,max_tokens=64,delay_seconds=0),
                  dict(text=LONG,previous=True,required='',max_tokens=512,delay_seconds=1)])
    fp=digest(wire([fixture['PROTOCOL'],plan]))
    return dict(plan=plan,approvals=[digest(wire([fixture['PROTOCOL'],fp,i])) for i in (1,2)])


def exercise(exe,cfg,root,scheduled,dual):
    base='/v2/runs' if scheduled else '/v1/tasks'
    field='state' if scheduled else 'phase'
    count=2 if scheduled else 1
    with running(exe,root,cfg,interruption_test=True) as (offer,send,pid,interrupt):
        if dual:assert health(exe,root)=='node_locked'
        peer,key=pair(offer,send)
        data=schedule(offer,peer) if scheduled else question(offer,peer,LONG,512)
        accepted=send('POST',base,key,data)
        assert accepted[field]==('queued' if scheduled else 'running')
        path=base+'/'+accepted['id']
        elapsed=interrupt_live(root,pid,interrupt,scheduled,dual)
    # A held lease must prevent admission, even with a stopped receipt.
    (root/'config.json').write_bytes(wire(cfg))
    if dual:
        assert health(exe,root)=='ready_to_recover'
        assert record(root)['phase']=='ready'
        key_file=root/'engine/api.key'
        old_key=key_file.read_bytes()
        key_file.write_bytes(b'x'*64)
        assert health(exe,root)=='unconfirmed'
        blocked=subprocess.run([exe,root/'config.json',root],cwd=root,env={'PATH':'/usr/bin:/bin'},
                               capture_output=True,timeout=15)
        assert blocked.returncode!=0 and not blocked.stdout and b'Busy' in blocked.stderr
        assert record(root)['phase']=='ready' and key_file.read_bytes()==b'x'*64
        key_file.write_bytes(old_key)
        assert health(exe,root)=='ready_to_recover'
    with (root/'engine/engine.lease').open('rb') as lease:
        fcntl.flock(lease,fcntl.LOCK_EX|fcntl.LOCK_NB)
        if dual:assert health(exe,root)=='lease_held'
        probe=subprocess.run([exe,root/'config.json',root],cwd=root,env={'PATH':'/usr/bin:/bin'},
                             capture_output=True,timeout=15)
        assert probe.returncode!=0 and not probe.stdout and b'Busy' in probe.stderr
        assert rows(root/'broker.sqlite',"SELECT count(*) FROM slots WHERE state='idle'")==[(0,)]
    def idle(n):
        assert rows(root/'broker.sqlite','SELECT state,grant_id FROM slots')==[('idle',None)]
        assert rows(root/'broker.sqlite',"SELECT state FROM grants")==[('released',)]*n
    with running(exe,root,cfg,prior=offer) as (_,send):
        idle(count)
        if dual:
            assert record(root)['phase']=='stopped' and record(root)['exit_code'] is None
            assert not any((root/'engine'/name).exists() for name in ['api.key','engine.sock','owner.json'])
            print('DUAL_RECOVERY mismatchedKeyDenied=true heldLeaseDenied=true cleaned=true unknownExit=true',flush=True)
        original=send('GET',path,key)
        assert original[field]=='unknown' and original['result'] is None and original['peer']==peer
        if scheduled:
            assert original['completed']==1 and original['fingerprint']==accepted['fingerprint']
            assert rows(root/'node.sqlite','SELECT plan,answer,lease FROM scheduled_runs')==[(None,None,None)]
        else:
            assert original['approval']==data['approval']
        for _ in range(2):
            assert send('POST',base,key,data)==original
        time.sleep(.65)
        assert send('GET',path,key)==original
        idle(count)
        print('UNKNOWN_FENCED','scheduled' if scheduled else 'direct',
              'heldLeaseDenied=true duplicateReads=2 replayed=0',flush=True)
        marker='ORANGE_'+secrets.token_hex(6)
        fresh=question(offer,peer,'Repeat this exact verification token without commentary: '+marker,96)
        new=send('POST','/v1/tasks',key,fresh)
        assert new['phase']=='running'
        def completed():
            receipt=send('GET','/v1/tasks/'+new['id'],key)
            if receipt['phase']=='running':
                return False
            assert receipt['phase']=='completed' and marker in receipt['result']
            return True
        wait_until(completed,140)
        idle(count+1)
        send('DELETE','/v1/device',key,status=204)
        send('GET',path,key,status=403)
        send('POST',base,key,data,status=403)
    with running(exe,root,cfg,prior=offer) as (_,send):
        send('GET','/v1/device',key,status=403)
        send('GET',path,key,status=403)
        idle(count+1)
        assert rows(root/'node.sqlite','SELECT count(answer) FROM tasks')==[(0,)]
        assert rows(root/'node.sqlite','SELECT count(plan),count(answer) FROM scheduled_runs')==[(0,0)]
        assert rows(root/'node.sqlite','SELECT count(*) FROM peers WHERE revoked=0')==[(0,)]
        for db in ('node.sqlite','broker.sqlite'):
            assert rows(root/db,'PRAGMA integrity_check')==[('ok',)]
    if dual:assert health(exe,root)=='clean'
    return elapsed


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--binary',required=True,type=Path)
    parser.add_argument('--runtime',required=True,type=Path)
    parser.add_argument('--dual',action='store_true',help='also interrupt the disposable guard child (macOS CPU)')
    args=parser.parse_args()
    runtime=args.runtime.resolve(strict=True)
    exe=args.binary.resolve(strict=True)
    lock=json.loads((Path(__file__).resolve().parents[1]/'config/local-model.lock.json').read_bytes())['model']
    build=json.loads((runtime/'build.json').read_bytes())
    assert lock['sha256']==build['model_sha256']==MODEL and not build['gpu_enabled']
    backend=runtime/'build/bin/llama-server'
    assert digest(backend.read_bytes())==build['executable_sha256']
    if args.dual:
        import platform
        assert platform.system()=='Darwin' and platform.machine()=='arm64'
        assert build['executable_sha256']=='d65c8c8f6ceafff9ba11130ba53e6572e1e0f8f2cc03b3aac6851776f4665a23'
    check_budget(lock)
    weight=runtime/(MODEL+'.gguf')
    elapsed=[]
    with weight_slot(weight,lock):
        for scheduled in (False,True):
            with tempfile.TemporaryDirectory(prefix='oa-cut-',dir='/private/tmp') as folder:
                cfg=dict(bind='127.0.0.1:0',allow_private_lan=False,executable=str(backend),
                         executable_sha256=build['executable_sha256'],model=str(weight))
                elapsed.append(exercise(exe,cfg,Path(folder),scheduled,args.dual))
    print(json.dumps(dict(node=digest(exe.read_bytes()),model=MODEL,backend=build['executable_sha256'],
        **({'dual_exit_ms':elapsed,'stale_receipts_reconciled':2} if args.dual else {'cleanup_ms':elapsed}),
        loopback=True,interrupted=2,completed_before_interrupt=[0,1],
        duplicate_posts=4,auto_replays=0,new_approvals_completed=2,released_grants=5,
        post_restart_revocations=2,remaining_answers=0,integrity='ok')))
