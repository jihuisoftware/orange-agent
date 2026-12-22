"""Actual paired TLS and 0.5B inference. Only disposable loopback nodes."""
import argparse
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import tempfile
import time
import uuid

H=runpy.run_path(str(Path(__file__).with_name('check-scheduled-node.py')))
MODEL=H['MODEL']
PROTOCOL='orange-owned-pool-v4'
POOL='/v4/pool'


def body(offer,peer,ticket,text):
    q=dict(id=str(uuid.uuid4()),device=offer['device'],peer=peer,purpose='answer-text-on-own-device',
           model_sha256=MODEL,text=text,max_tokens=64,expires=ticket['expires'])
    return dict(ticket=ticket,question=q,approval=H['digest'](H['wire']([PROTOCOL,ticket,q])))


def verify(exe,root,cfg):
    def control(*args):
        return json.loads(subprocess.check_output([exe,'--control',root,*args],timeout=10))
    with H['running'](exe,root,cfg) as (identity,send):
        peer,key=H['pair'](identity,send)
        assert not control('status')['pool']
        send('GET',POOL,key,status=404)
    with H['running'](exe,root,cfg,identity,pool=True) as (_,send):
        assert control('status')['pool']
        send('GET',POOL,status=403)
        control('pair')
        peer2,key2=H['pair'](json.loads((root/'pair.json').read_bytes()),send)
        state=send('GET',POOL,key)
        assert state['protocol']==PROTOCOL and state['state']=='idle'
        assert state['device']['peer']==peer
        assert set(state)=={'protocol','device','state','ticket'}
        first=state['ticket']
        assert send('GET',POOL,key)['ticket']==first
        send('POST',POOL+'/tasks',key2,body(identity,peer2,first,'not permitted'),409)
        control('pause')
        paused=send('GET',POOL,key)
        assert paused['state']=='paused' and paused['ticket'] is None
        control('resume')
        send('POST',POOL+'/tasks',key,body(identity,peer,first,'pause fence'),409)
        before_restart=send('GET',POOL,key)['ticket']
    with H['running'](exe,root,cfg,identity,pool=True) as (_,send):
        send('POST',POOL+'/tasks',key,body(identity,peer,before_restart,'restart fence'),409)
        active=send('GET',POOL,key)['ticket']
        alternative=send('GET',POOL,key2)['ticket']
        denied=body(identity,peer,active,'original')
        denied['question']['text']='different'
        send('POST',POOL+'/tasks',key,denied,409)
        code='ORANGE_'+uuid.uuid4().hex[:8]
        q=body(identity,peer,active,'Repeat this exact verification token without commentary: '+code)
        path='/v1/tasks/'+q['question']['id']
        # Deliberate protocol-level duplicate, never a desktop retry.
        for _ in range(2):
            r=send('POST',POOL+'/tasks',key,q)
            assert r['approval']==q['approval'] and r['phase'] in ('running','completed')
        send('GET',path,key2,status=404)
        end=time.monotonic()+140
        while r['phase']=='running' and time.monotonic()<end:
            time.sleep(.15)
            r=send('GET',path,key)
        assert r['phase']=='completed' and code in r['result'],r['phase']
        send('POST',POOL+'/tasks',key2,body(identity,peer2,alternative,'other stale peer'),409)
        send('POST',POOL+'/tasks',key,body(identity,peer,active,'reused ticket'),409)
        revoke=send('GET',POOL,key2)['ticket']
        control('revoke',peer2)
        send('POST',POOL+'/tasks',key2,body(identity,peer2,revoke,'revoked peer'),403)
        assert send('DELETE',path,key)['phase']=='deleted'
        assert send('POST',POOL+'/tasks',key,q)['phase']=='deleted'
        assert control('status')['active'] is None
    with sqlite3.connect(root/'node.sqlite') as conn:
        assert conn.execute('SELECT count(*),count(answer) FROM tasks').fetchone()==(1,0)
    print('POOL_NODE defaultOff=true pauseFence=true restartFence=true peerFence=true revoked=true realCPU=true tasks=1 replayAfterDelete=deleted')


def main():
    p=argparse.ArgumentParser()
    p.add_argument('--binary',type=Path,required=True)
    p.add_argument('--runtime',type=Path,required=True)
    args=p.parse_args()
    if not __debug__:
        raise RuntimeError('Assertions required')
    os.umask(0o077)
    runtime=args.runtime.resolve(strict=True)
    build=json.loads((runtime/'build.json').read_bytes())
    assert build['model_sha256']==MODEL and build['gpu_enabled'] is False
    cfg=dict(bind='127.0.0.1:0',allow_private_lan=False,model=str(runtime/(MODEL+'.gguf')),
             executable=str(runtime/'build/bin/llama-server'),executable_sha256=build['executable_sha256'])
    with tempfile.TemporaryDirectory(dir='/private/tmp' if Path('/private/tmp').is_dir() else '/tmp',prefix='oa-pool-') as work:
        verify(args.binary.resolve(strict=True),Path(work),cfg)


if __name__=='__main__':
    main()
