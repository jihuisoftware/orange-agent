"""Exercise endpoint enrollment through an existing personal LAN pair.
All profiles, keys, ports and the local TLS certificate are disposable.
"""
from pathlib import Path
import argparse
import json
import os
import runpy
import sqlite3
import subprocess
import tempfile
import time
import uuid

from local_test_model_memory import check_budget,weight_slot

ROOT=Path(__file__).resolve().parents[1]
lib=runpy.run_path(str(ROOT/'scripts/check-network.py'))
wire,owned,serving=lib['wire'],lib['owned'],lib['serving']


def exercise(base,runtime,bins):
    caller=base/'caller'
    owner=base/'provider'
    authority=base/'control'
    for folder in (caller,owner,authority):folder.mkdir(mode=0o700)
    worker=bins/'orange-personal-node'
    ctl=bins/'network-coordinator'
    def admin(*args):
        return json.loads(subprocess.check_output([worker,'--control',owner,*args],timeout=10))
    def control(op,path,*args):
        return subprocess.check_output([ctl,op,path,*args],timeout=25)
    consumer=control('keygen',caller).decode().strip()
    coordinator=control('keygen',authority).decode().strip()
    profile=json.loads((runtime/'build.json').read_bytes())
    assert profile['gpu_enabled'] is False and profile['model_sha256']==owned['MODEL']
    cfg=dict(bind='127.0.0.1:0',allow_private_lan=False,
             executable=str(runtime/'build/bin/llama-server'),executable_sha256=profile['executable_sha256'],
             model=str(runtime/(owned['MODEL']+'.gguf')))
    (owner/'config.json').write_bytes(wire(cfg))
    with owned['running'](worker,owner,cfg) as (offer,send):
        peer,key=owned['pair'](send,offer)
        new=str(uuid.uuid4())
        req=dict(request_id=new,device=offer['device'],peer=peer,caller=consumer)
        path='network/requests'
        query=path+'/'+new
        send('POST',path,403,key,req)
        admin('network-open')
        send('POST',path,403,None,req)
        send('POST',path,403,key,dict(req,peer=str(uuid.uuid4())))
        issued=send('POST',path,200,key,req)
        assert issued==send('POST',path,200,key,req) and issued['state']=='pending'
        assert issued['route'] is None and issued['registration']==req
        assert admin('network-status')['bindings']==[issued]
        node=issued['node']
        binding=base/'tuple.json'
        binding.write_bytes(control('propose',authority,consumer,node))
        with serving(ctl,'managed',authority,binding,'300',with_process=True) as (relay,managed):
            route=dict(coordinator=coordinator,relay=relay,binding=json.loads(binding.read_bytes()))
            approval=owner/f'network-{new}.json'
            approval.write_bytes(wire(dict(registration=req,route=route)))
            assert admin('network-approve',new)==dict(approved=new)
            assert send('GET',query,200,key)['route']==route
            args=[relay,coordinator,binding]
            assert json.loads(control('approve',caller,*args,node))['state'] in ('ready','pending')
            deadline=time.monotonic()+30
            while send('GET',query,200,key)['state']!='ready':
                assert time.monotonic()<deadline
                time.sleep(.3)
            def call(op,data=''):
                result=subprocess.check_output([bins/'examples/owned-link','call',caller,*args],
                    input=wire(dict(operation=op,payload=data)),timeout=35)
                return json.loads(result)
            assert call('models')==[call('describe')]
            assert call('readiness')['state']=='idle'
            marker='ORANGE_LINK_510'
            task=owned['question'](offer,peer,'Repeat this exact verification token without commentary: '+marker)
            uid=task['question']['id']
            receipt=call('submit',wire(task).decode())
            deadline=time.monotonic()+155
            while receipt['phase']=='running':
                assert time.monotonic()<deadline
                time.sleep(.3)
                receipt=call('get',uid)
            assert receipt['approval']==task['approval'] and receipt['id']==uid and receipt['peer']==peer
            assert receipt['phase']=='completed' and marker in receipt['result']
            assert call('forget',uid)['phase']=='deleted'
            assert admin('network-revoke',new)['blocked']==new
            assert send('GET',query,200,key)['state'] in ('revoking','revoked')
            assert managed.wait(timeout=20)==0
            assert send('GET',query,200,key)['state']=='revoked'
            assert send('GET','device',200,key)['peer']==peer
            send('DELETE','device',204,key)
    with sqlite3.connect((owner/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('select status,secret is null from personal_links').fetchall()==[('revoked',1)]
        assert db.execute('select id,state,answer from tasks').fetchall()==[(uid,'deleted',None)]
    print('NETWORK_ENROLLMENT lan=authenticated operator=required model=0.5B jobs=1 relay=closed withdrawn=true key_erased=true lan_preserved=true')


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('--runtime',required=True,type=Path)
    parser.add_argument('--bin',type=Path,default=ROOT/'target/debug')
    opts=parser.parse_args()
    runtime=opts.runtime.resolve(strict=True)
    lock=json.loads((ROOT/'config/local-model.lock.json').read_bytes())['model']
    assert lock['sha256']==owned['MODEL']
    check_budget(lock)
    os.umask(0o077)
    with weight_slot(runtime/(owned['MODEL']+'.gguf'),lock),tempfile.TemporaryDirectory(
            dir='/private/tmp' if Path('/private/tmp').is_dir() else '/tmp',prefix='oa-net-enroll-') as temp:
        exercise(Path(temp),runtime,opts.bin.resolve(strict=True))
