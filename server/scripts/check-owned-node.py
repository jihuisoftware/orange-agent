#!/usr/bin/env python3.12
"""Real 0.5B over pinned loopback TLS. Two peers, one physical machine, no account."""
from contextlib import contextmanager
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
import uuid
from urllib.parse import urlsplit

from local_test_model_memory import check_budget, weight_slot

ROOT = Path(__file__).resolve().parents[1]
MODEL = '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


def sha(data):
    return hashlib.sha256(data).hexdigest()


def wire(value):
    return json.dumps(value, ensure_ascii=False, separators=(',', ':')).encode()


@contextmanager
def running(exe, root, cfg):
    child = subprocess.Popen([exe, root / 'config.json', root, '--pair'], cwd=root,
                             stdout=subprocess.PIPE, env={'PATH':'/usr/bin:/bin'})
    try:
        with selectors.DefaultSelector() as channel:
            channel.register(child.stdout, selectors.EVENT_READ)
            assert channel.select(15), 'no ready signal'
            hello = json.loads(child.stdout.readline())
        offer = json.loads((root / 'pair.json').read_bytes())
        assert hello['endpoint'] == offer['endpoint'] and hello['device'] == offer['device']
        addr = urlsplit(offer['endpoint'])
        assert addr.scheme == 'https' and addr.hostname == '127.0.0.1'
        if cfg['bind'].endswith(':0'):
            cfg['bind'] = addr.netloc
            (root / 'config.json').write_bytes(wire(cfg))
        else:
            assert cfg['bind'] == addr.netloc
        cert = bytes.fromhex(offer['cert_hex'])
        assert sha(cert) == offer['device']
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.load_verify_locations(cadata=cert)

        def send(method, path, expected, key=None, data=None, abandon=False):
            conn = http.client.HTTPSConnection(addr.hostname, addr.port, context=ctx, timeout=12)
            try:
                headers = {'Content-Type':'application/json'}
                if key:
                    headers['Authorization'] = 'Bearer ' + key
                conn.connect()
                assert conn.sock.getpeercert(binary_form=True) == cert
                conn.request(method, '/v1/'+path, body=None if data is None else wire(data), headers=headers)
                response = conn.getresponse()
                assert response.status == expected, (path, expected, response.status)
                assert response.getheader('Cache-Control') == 'no-store'
                if expected == 200 and not abandon:
                    return json.loads(response.read())
            finally:
                conn.close()
        yield offer, send
    finally:
        if child.poll() is None:
            child.send_signal(signal.SIGINT)
        try:
            assert child.wait(35) == 0
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()
            raise


def pair(send, offer):
    peer = str(uuid.uuid4())
    key = secrets.token_hex(32)
    req = dict(device=offer['device'], peer=peer, code=offer['code'], verifier=sha(key.encode()))
    send('POST', 'pair', 403, data={**req, 'code':'f'*64})
    status = send('POST', 'pair', 200, data=req)
    assert status['peer'] == peer and status['model_sha256'] == MODEL
    send('POST', 'pair', 403, data=req)
    assert send('GET','device',200,key) == status
    return peer,key


def question(offer, peer, text):
    q = dict(id=str(uuid.uuid4()),device=offer['device'],peer=peer,purpose='answer-text-on-own-device',
             model_sha256=MODEL,text=text,max_tokens=96,expires=int(time.time())+100)
    return dict(question=q,approval=sha(wire([offer['protocol'],q])))


def wait(send, key, item, phase):
    until = time.monotonic()+185
    while time.monotonic()<until:
        r = send('GET','tasks/'+item['question']['id'],200,key)
        assert r['approval']==item['approval'] and r['peer']==item['question']['peer']
        if r['phase'] not in ('running','cancelling'):
            assert r['phase']==phase, r['phase']
            return r
        assert r['result'] is None
        time.sleep(.15)
    raise TimeoutError('original receipt did not settle')


def exercise(exe,runtime,root):
    manifest=json.loads((runtime/'build.json').read_bytes())
    assert manifest['model_sha256']==MODEL and manifest['gpu_enabled'] is False
    cfg=dict(bind='127.0.0.1:0',allow_private_lan=False,executable=str(runtime/'build/bin/llama-server'),
             executable_sha256=manifest['executable_sha256'],model=str(runtime/(MODEL+'.gguf')))
    (root/'config.json').write_bytes(wire(cfg))
    def control(*args):
        return json.loads(subprocess.check_output([exe,'--control',root,*args],cwd=root,timeout=10))
    marker='ORANGE_'+secrets.token_hex(8)
    with running(exe,root,cfg) as (offer,send):
        peer,key=pair(send,offer)
        assert control('status')['peers']==[peer] and not (root/'pair.json').exists()
        assert control('pause')['paused'] is True
        held=question(offer,peer,'must not run while paused')
        send('POST','tasks',503,key,held)
        send('GET','tasks/'+held['question']['id'],404,key)
        assert control('resume')['paused'] is False
        task=question(offer,peer,'Repeat this exact verification token without commentary: '+marker)
        path='tasks/'+task['question']['id']
        send('POST','tasks',403,key,dict(task,question=dict(task['question'],text='changed')))
        send('POST','tasks',403,key,dict(task,approval='0'*64))
        swapped=dict(task['question'],backend='nvidia-llama.cpp')
        send('POST','tasks',409,key,dict(question=swapped,approval=sha(wire([offer['protocol'],swapped]))))
        send('GET',path,404,key)
        send('POST','tasks',200,key,task,abandon=True)
        # Lost response. Recovery uses GET only.
        answer=wait(send,key,task,'completed')
        assert marker in answer['result']
        assert send('POST','tasks',200,key,task)==answer
        assert json.loads((root/'engine/process.json').read_bytes())['phase']=='stopped'
        print('PASS real 0.5B pinned TLS, one-use pairing, denied tampering, lost reply and verified text',flush=True)
    with running(exe,root,cfg) as (again,send):
        assert offer['device']==again['device']
        peer2,key2=pair(send,again)
        assert peer!=peer2
        send('GET',path,404,key2)
        send('POST',path+'/cancel',404,key2)
        send('DELETE',path,404,key2)
        assert send('GET',path,200,key)==answer
        assert send('DELETE',path,200,key)['result'] is None
        assert send('POST','tasks',200,key,task)['phase']=='deleted'
        other=question(again,peer2,'Write a long explanation of addition.')
        assert send('POST','tasks',200,key2,other)['phase']=='running'
        send('POST','tasks/'+other['question']['id']+'/cancel',200,key2)
        assert wait(send,key2,other,'cancelled')['result'] is None
        send('DELETE','device',204,key2)
        send('GET','device',403,key2)
        assert control('pair')['file']=='pair.json'
        peer3,key3=pair(send,json.loads((root/'pair.json').read_bytes()))
        revoked=question(again,peer3,'This run will be withdrawn.')
        assert send('POST','tasks',200,key3,revoked)['phase']=='running'
        assert control('revoke',peer3)['revoked']==peer3
        send('GET','device',403,key3)
        send('GET','tasks/'+revoked['question']['id'],403,key3)
        until=time.monotonic()+30
        while control('status')['active'] is not None:
            assert time.monotonic()<until
            time.sleep(.1)
        assert control('status')['peers']==[peer]
        print('PASS private owner controls, pause, new pairing and active peer revocation',flush=True)
        send('DELETE','device',204,key)
        send('GET',path,403,key)
    with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT count(*),count(answer) FROM tasks').fetchone()==(3,0)
        assert db.execute('SELECT count(*) FROM peers WHERE NOT revoked').fetchone()==(0,)
        assert db.execute('PRAGMA integrity_check').fetchone()==('ok',)
    with sqlite3.connect((root/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        rows = db.execute("SELECT state,mode FROM grants ORDER BY rowid").fetchall()
        assert rows==[('released','local')]*3,rows
        assert db.execute("SELECT state FROM slots WHERE device_id='cpu'").fetchone()==('idle',)
        assert db.execute("SELECT count(*) FROM broker_events WHERE kind='slot.reconciled'").fetchone()[0]>=5
    print('PASS three local reservations, confirmed cleanup, idle after cancellation, no cloud leases')
    print('PASS restart, cross-peer isolation, cancellation, deletion fence, revocation and no replay')
    return dict(passed=True,model_sha256=MODEL,backend_sha256=manifest['executable_sha256'],
                device=offer['device'],single_machine=True,peers=3,started_tasks=3,accepted_answers=1,
                cancelled=1,owner_revoked=1,confirmed_local_releases=3,unrevoked_peers=0,remaining_answers=0,gpu_verified=False,multi_machine=False)


if __name__=='__main__':
    import argparse
    parser=argparse.ArgumentParser()
    parser.add_argument('--binary',type=Path,required=True)
    parser.add_argument('--runtime',type=Path,required=True)
    args=parser.parse_args()
    if not __debug__:raise RuntimeError('Assertions required')
    lock=json.loads((ROOT/'config/local-model.lock.json').read_bytes())['model']
    assert lock['sha256']==MODEL
    check_budget(lock)
    os.umask(0o077)
    temp='/private/tmp' if Path('/private/tmp').is_dir() else '/tmp'
    with weight_slot(args.runtime/(MODEL+'.gguf'), lock), tempfile.TemporaryDirectory(dir=temp,prefix='oa-own-') as directory:
        proof=exercise(args.binary.resolve(strict=True),args.runtime.resolve(strict=True),Path(directory))
    print(json.dumps(proof))
