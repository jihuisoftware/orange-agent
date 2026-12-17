#!/usr/bin/env python3
"""Two real text invocations over pinned loopback TLS. Never modifies an installed node."""
from contextlib import contextmanager
import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import secrets
import selectors
import signal
import sqlite3
import ssl
import subprocess
import tempfile
import time
from urllib.parse import urlsplit
import uuid

MODEL='74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'
PROTOCOL='orange-owned-run-v2'


def wire(v):
    return json.dumps(v,separators=(',',':'),ensure_ascii=False).encode()


def digest(v):
    return hashlib.sha256(v).hexdigest()


@contextmanager
def running(exe,root,cfg,prior=None,workspaces=False,pool=False,vm=None,cargo=None,*,interruption_test=False):
    config=root/'config.json'
    config.write_bytes(wire(cfg))
    proc=subprocess.Popen([exe,config,root,*(['--pair'] if prior is None else []),*(['--workspaces'] if workspaces else []),*(['--pool'] if pool else []),*(['--rust-vm',*vm] if vm else []),*(['--cargo-vm',*cargo] if cargo else [])],cwd=root,env={'PATH':'/usr/bin:/bin'},stdout=subprocess.PIPE)
    interrupted=False
    def interrupt(*,include_guard=False,before_guard_exit=None):
        nonlocal interrupted
        assert interruption_test and not interrupted and proc.poll() is None
        if include_guard:
            # Freeze our own node first, so it cannot reap the guard and allow
            # reuse of its PID. Select only its one live, exact-image child.
            proc.send_signal(signal.SIGSTOP)
            try:
                waited,status=os.waitpid(proc.pid,os.WUNTRACED)
                assert waited==proc.pid and os.WIFSTOPPED(status)
                child,=subprocess.check_output(['/usr/bin/pgrep','-P',str(proc.pid)],text=True,timeout=5).split()
                info=subprocess.check_output(['/bin/ps','-ww','-p',child,'-o','ppid=,command='],text=True,timeout=5)
                ppid,cmd=info.strip().split(None,1)
                assert int(ppid)==proc.pid and cmd==str(exe)+' --personal-inference'
                if before_guard_exit is not None:
                    before_guard_exit()
                assert proc.poll() is None
                os.kill(int(child),signal.SIGKILL)
            except BaseException:
                if proc.poll() is None:proc.send_signal(signal.SIGCONT)
                raise
        proc.kill()
        interrupted=True
        assert proc.wait(timeout=12)==-signal.SIGKILL
    try:
        with selectors.DefaultSelector() as sel:
            sel.register(proc.stdout,selectors.EVENT_READ)
            assert sel.select(20),'node did not start'
            hello=json.loads(proc.stdout.readline())
        offer=prior if prior is not None else json.loads((root/'pair.json').read_bytes())
        cert=bytes.fromhex(offer['cert_hex'])
        address=urlsplit(offer['endpoint'])
        assert address.hostname=='127.0.0.1' and address.scheme=='https'
        assert digest(cert)==offer['device']==hello['device'] and offer['endpoint']==hello['endpoint']
        assert address.netloc==cfg['bind'] or cfg['bind']=='127.0.0.1:0'
        cfg['bind']=address.netloc
        context=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.load_verify_locations(cadata=cert)

        def send(method,path,key=None,value=None,status=200):
            c=http.client.HTTPSConnection(address.hostname,address.port,context=context,timeout=10)
            try:
                c.connect()
                assert c.sock.getpeercert(binary_form=True)==cert
                headers={'Content-Type':'application/json'}
                if key:
                    headers['Authorization']='Bearer '+key
                c.request(method,path,headers=headers,body=wire(value) if value else None)
                r=c.getresponse()
                assert r.status==status,(path,r.status,status)
                assert r.getheader('Cache-Control')=='no-store'
                if status==200:
                    return json.loads(r.read())
            finally:
                c.close()
        if interruption_test:
            yield offer,send,proc.pid,interrupt
        else:
            yield offer,send
    finally:
        if proc.poll() is None:
            proc.send_signal(signal.SIGINT)
        try:
            assert proc.wait(35)==(-signal.SIGKILL if interrupted else 0)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
            raise


def pair(offer,send):
    peer=str(uuid.uuid4())
    key=secrets.token_hex(32)
    result=send('POST','/v1/pair',value=dict(device=offer['device'],peer=peer,
        code=offer['code'],verifier=digest(key.encode())))
    assert result['device']==offer['device'] and result['peer']==peer and result['model_sha256']==MODEL
    assert result['backend']==offer.get('backend','cpu-llama.cpp')
    return peer,key


def exercise(exe,cfg,root,delay):
    def control(action):
        return json.loads(subprocess.check_output([exe,'--control',root,action],timeout=10))
    def wait_for(send,phase,count):
        until=time.monotonic()+220
        while time.monotonic()<until:
            r=send('GET',path,key)
            assert r['fingerprint']==fp and r['peer']==peer and r['id']==plan['id']
            if r['state']==phase and r['completed']==count:
                return r
            assert r['state'] in ('queued','running'),(r['state'],r['completed'])
            assert r['result'] is None
            time.sleep(.15)
        raise TimeoutError('no confirmed result')
    marker=str(10000+secrets.randbelow(90000))
    with running(exe,root,cfg) as (offer,send):
        peer,key=pair(offer,send)
        now=int(time.time())
        backend=offer.get('backend','cpu-llama.cpp')
        plan=dict(id=str(uuid.uuid4()),peer=peer,device=offer['device'],backend=backend,
            model_sha256=MODEL,purpose='scheduled-private-text',approve_by=now+110,start_at=now+delay,
            deadline=now+600,steps=[
                dict(text='Repeat this exact code and nothing else: '+marker,previous=False,
                     required=marker,max_tokens=64,delay_seconds=0),
                dict(text='Repeat only the five digit code from the previous answer.',previous=True,
                     required=marker,max_tokens=64,delay_seconds=6)])
        fp=digest(wire([PROTOCOL,plan]))
        approvals=[digest(wire([PROTOCOL,fp,n])) for n in (1,2)]
        req=dict(plan=plan,approvals=approvals)
        path='/v2/runs/'+plan['id']
        send('POST','/v2/runs',key,dict(plan=plan,approvals=approvals[:1]),403)
        send('POST','/v2/runs',key,dict(plan=dict(plan,start_at=now),approvals=approvals),403)
        send('GET',path,key,status=404)
        queued=send('POST','/v2/runs',key,req)
        assert queued['state']=='queued' and queued['fingerprint']==fp
        assert control('pause')['paused']
    with running(exe,root,cfg,offer) as (again,send):
        assert again['device']==plan['device']
        assert control('status')['paused']
        assert send('POST','/v2/runs',key,req)==queued
        assert not control('resume')['paused']
        assert control('pair')['file']=='pair.json'
        peer2,key2=pair(json.loads((root/'pair.json').read_bytes()),send)
        assert peer!=peer2
        send('GET',path,key2,status=404)
        send('POST',path+'/cancel',key2,status=404)
        send('DELETE',path,key2,status=404)
        send('DELETE','/v1/device',key2,status=204)
        print(json.dumps(dict(ready=True,scheduled=plan['start_at'],backend=backend)),flush=True)
        # No client polling or active HTTP connections during the scheduled start.
        time.sleep(max(0,plan['start_at']-time.time()+1))
        first=wait_for(send,'queued',1)
        assert first['result'] is None
        assert json.loads((root/'engine/process.json').read_bytes())['phase']=='stopped'
    with running(exe,root,cfg,offer) as (_,send):
        assert send('GET',path,key)==first
        final=wait_for(send,'completed',2)
        assert marker in final['result']
        assert send('POST','/v2/runs',key,req)==final
        engine=json.loads((root/'engine/process.json').read_bytes())
        assert engine['phase']=='stopped' and engine['cpu_only']==('nvidia' not in cfg)
        assert send('DELETE',path,key)['state']=='deleted'
        assert send('POST','/v2/runs',key,req)['result'] is None
        send('DELETE','/v1/device',key,status=204)
        send('GET',path,key,status=403)
    with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT count(*),count(answer),count(plan),count(lease) FROM scheduled_runs').fetchone()==(1,0,0,0)
        assert db.execute('SELECT count(*) FROM peers WHERE NOT revoked').fetchone()==(0,)
    with sqlite3.connect((root/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT state,mode FROM grants').fetchall()==[('released','local')]*2
        assert db.execute('SELECT state FROM slots').fetchall()==[('idle',)]
    print(json.dumps(dict(passed=True,backend=backend,model=MODEL,invocations=2,
        verified_dependency=True,restarts=2,replay_dispatched=0,retained_payloads=0,
        local_grants_released=2,finished=int(time.time()))),flush=True)


if __name__=='__main__':
    if not __debug__:
        raise RuntimeError('assertions required')
    os.umask(0o077)
    p=argparse.ArgumentParser()
    p.add_argument('--binary',type=Path,required=True)
    source=p.add_mutually_exclusive_group(required=True)
    source.add_argument('--runtime',type=Path)
    source.add_argument('--gpu-config',type=Path)
    p.add_argument('--delay',type=int,default=4)
    args=p.parse_args()
    assert 3<=args.delay<=120
    if args.runtime:
        runtime=args.runtime.resolve(strict=True)
        build=json.loads((runtime/'build.json').read_bytes())
        assert build['model_sha256']==MODEL and build['gpu_enabled'] is False
        cfg=dict(executable=str(runtime/'build/bin/llama-server'),executable_sha256=build['executable_sha256'],
                 model=str(runtime/(MODEL+'.gguf')))
    else:
        cfg=json.loads(args.gpu_config.read_bytes())
        assert cfg['nvidia']['uuid'].startswith('GPU-')
    cfg.update(bind='127.0.0.1:0',allow_private_lan=False)
    with tempfile.TemporaryDirectory(dir='/private/tmp' if Path('/private/tmp').is_dir() else '/tmp',prefix='oa-run-') as tmp:
        exercise(args.binary.resolve(strict=True),cfg,Path(tmp),args.delay)
