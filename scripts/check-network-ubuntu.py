"""Two hosts, one private relay via an existing operator SSH control socket.
Only the relay is forwarded. Neither the LAN service nor GPU port is forwarded.
This is not a NAT traversal or off-LAN acceptance test.
"""
from contextlib import contextmanager
from pathlib import Path
import argparse
import hashlib
import json
import os
import re
import runpy
import selectors
import shlex
import subprocess
import tempfile
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
network = runpy.run_path(str(ROOT/'scripts/check-network.py'))
wire, serving = network['wire'], network['serving']
NINE = '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d'
NODE = '3867f597c4b0a8f057f662f0a59432315a9a681d2cb9de377abd3bf00bfab9ec'
RELEASE = 'fc5a285a716674dff75648c910cdd72083b6906fceee13fefc41feb8f51d49d7'

REMOTE = r'''
from pathlib import Path
import hashlib,http.client,json,os,secrets,select,signal,sqlite3,ssl,subprocess,sys,tempfile,uuid
from contextlib import contextmanager
from urllib.parse import urlsplit
os.umask(0o077)
live=Path.home()/'.local/share/orange-personal'
app=Path.home()/'.local/share/orange-agent-dev/releases'/sys.argv[1]
exe=app/'node'
assert hashlib.sha256(exe.read_bytes()).hexdigest()==sys.argv[2]
assert json.loads((app/'app/release.json').read_bytes())['version']=='3.0.0+101'
nine=sys.argv[3]
def status():
    return json.loads(subprocess.check_output([live/'node','--control',live/'state','status'],timeout=6))
def idle():
    current=status()
    assert not current.get('active') and not current['paused'] and not current['quarantined']
    free=subprocess.check_output(['nvidia-smi','--query-gpu=memory.free','--format=csv,noheader,nounits'],text=True,timeout=6)
    assert int(free.splitlines()[0])>=10500
    return current
@contextmanager
def serve(*args):
    with subprocess.Popen(args,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE) as child:
        try:
            assert select.select([child.stdout],[],[],45)[0]
            greeting=child.stdout.readline(4096)
            assert greeting and child.poll() is None
            yield greeting
        finally:
            if child.poll() is None:child.send_signal(signal.SIGINT)
            assert child.wait(timeout=40)==0
prior=idle()
with tempfile.TemporaryDirectory(prefix='oa-net-gpu-',dir='/var/tmp') as folder:
    base=Path(folder)
    source=sys.stdin.buffer
    for name in ['network-coordinator','owned-link']:
        size,checksum=json.loads(source.readline(1024))
        assert 0<size<135000000
        data=source.read(size)
        assert len(data)==size and hashlib.sha256(data).hexdigest()==checksum
        dest=base/name
        dest.write_bytes(data)
        dest.chmod(0o700)
        del data
    ctl=base/'network-coordinator'
    nodeid=subprocess.check_output([ctl,'keygen',base],text=True,timeout=8).strip()
    print(nodeid,flush=True)
    assert select.select([sys.stdin],[],[],90)[0]
    cfg=json.loads(source.readline(4096))
    url=cfg['url']
    assert url.startswith('http://127.0.0.1:')
    binding=cfg['binding']
    assert binding['node']==nodeid
    peerfile=base/'pairing.json'
    peerfile.write_text(json.dumps(binding))
    args=[url,cfg['coordinator'],peerfile]
    approved=subprocess.check_output([ctl,'approve',base,*args,binding['caller']],timeout=24)
    assert json.loads(approved)['state']=='ready'
    idle()
    profile=json.loads((live/'config.json').read_bytes())
    assert profile.get('model_id','qwen2.5-0.5b')=='qwen2.5-0.5b'
    profile.update(bind='127.0.0.1:0',allow_private_lan=False)
    root=base/'origin'
    root.mkdir()
    (root/'studio-9b.enabled').write_text(nine)
    (root/'config.json').write_text(json.dumps(profile))
    with serve(exe,root/'config.json',root,'--pair') as raw:
        offer=json.loads((root/'pair.json').read_bytes())
        assert offer['backend']=='nvidia-llama.cpp' and json.loads(raw)['device']==offer['device']
        cert=bytes.fromhex(offer['cert_hex'])
        assert hashlib.sha256(cert).hexdigest()==offer['device']
        addr=urlsplit(offer['endpoint'])
        assert addr.scheme=='https' and addr.hostname=='127.0.0.1'
        context=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.load_verify_locations(cadata=cert)
        key=secrets.token_hex(32)
        peer=str(uuid.uuid4())
        def send(method,path,body=None):
            conn=http.client.HTTPSConnection(addr.hostname,addr.port,context=context,timeout=6)
            try:
                conn.connect()
                assert conn.sock.getpeercert(binary_form=True)==cert
                headers={'Content-Type':'application/json'} if body else {'Authorization':'Bearer '+key}
                conn.request(method,'/v1/'+path,body=json.dumps(body) if body else None,headers=headers)
                r=conn.getresponse()
                assert r.status==(200 if body else 204)
                r.read()
            finally:
                conn.close()
        send('POST','pair',dict(device=offer['device'],peer=peer,code=offer['code'],
             verifier=hashlib.sha256(key.encode()).hexdigest()))
        (base/'target.json').write_text(json.dumps(dict(endpoint=offer['endpoint'],device=offer['device'],
              cert_hex=offer['cert_hex'],peer=peer,key=key,binding=binding)))
        with serve(base/'owned-link','serve',base,*args) as hello:
            assert hello.strip()==b'READY'
            print(json.dumps(dict(device=offer['device'],peer=peer)),flush=True)
            assert select.select([sys.stdin],[],[],220)[0]
            assert source.readline(32)==b'done\n'
        send('DELETE','device')
    with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute("select state,answer from tasks").fetchall()==[('deleted',None)]
        assert db.execute("select count(*) from peers where revoked=0").fetchone()[0]==0
    with sqlite3.connect((root/'studio9/broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute("select state from slots").fetchall()==[('idle',)]
        assert db.execute("select state from grants").fetchall()==[('released',)]
    process=json.loads((root/'studio9/engine/process.json').read_bytes())
    assert process['model_sha256']==nine and process['phase']=='stopped' and process['cpu_only'] is False
    assert not (root/'engine/process.json').exists()
after=status()
assert prior['peers']==after['peers'] and prior['device']==after['device']
print('GPU_IDLE preserved=true retained=0 grants_released=1',flush=True)
'''


def receive(child,limit):
    with selectors.DefaultSelector() as ready:
        ready.register(child.stdout,selectors.EVENT_READ)
        if not ready.select(limit):
            raise TimeoutError('remote test not ready')
    line=child.stdout.readline(4096)
    if not line:raise RuntimeError('remote verification stopped')
    return line.strip()


@contextmanager
def forward(ssh,host,port):
    spec=['-R',f'127.0.0.1:{port}:127.0.0.1:{port}',host]
    subprocess.run([*ssh,'-O','forward',*spec],check=True,timeout=10)
    try:yield
    finally:subprocess.run([*ssh,'-O','cancel',*spec],check=True,timeout=10)


def exercise(root,host,ssh,remote,linux,mac):
    for name in ['network-coordinator','owned-link']:
        data=(linux/name).read_bytes()
        assert data.startswith(b'\x7fELF') and len(data)<135000000
        remote.stdin.write(wire([len(data),hashlib.sha256(data).hexdigest()])+b'\n')
        remote.stdin.write(data)
    remote.stdin.flush()
    peer=receive(remote,40).decode()
    assert re.fullmatch('[a-f0-9]{64}',peer)
    control=mac/'network-coordinator'
    caller,coord=root/'caller',root/'authority'
    caller.mkdir()
    coord.mkdir()
    caller_id,coord_id=[subprocess.check_output([control,'keygen',x],text=True).strip() for x in (caller,coord)]
    pairing=root/'binding.json'
    pairing.write_bytes(subprocess.check_output([control,'propose',coord,caller_id,peer]))
    with serving(mac/'network-relay','0','420',coord_id,caller_id,peer) as url:
        assert url.startswith('http://127.0.0.1:')
        port=int(url.split(':')[-1].strip('/'))
        args=[url,coord_id,pairing]
        with forward(ssh,host,port),serving(control,'serve',coord,url) as hello:
            assert hello=='READY '+coord_id
            def decision(name):
                return json.loads(subprocess.check_output([control,name,caller,*args,peer],timeout=26))['state']
            assert decision('approve')=='pending'
            remote.stdin.write(wire(dict(url=url,coordinator=coord_id,binding=json.loads(pairing.read_bytes())))+b'\n')
            remote.stdin.flush()
            origin=json.loads(receive(remote,80))
            def call(op,body=''):
                output=subprocess.check_output([mac/'examples/owned-link','call',caller,*args],
                    input=wire(dict(operation=op,payload=body)),timeout=42)
                return json.loads(output)
            assert any(d['model_sha256']==NINE and d['device']==origin['device'] and d['peer']==origin['peer'] for d in call('models'))
            assert call('readiness')['state']=='idle'
            marker='ORANGE_NET_519'
            question=dict(id=str(uuid.uuid4()),device=origin['device'],peer=origin['peer'],purpose='answer-text-on-own-device',
                backend='nvidia-llama.cpp',model_sha256=NINE,text='Repeat exactly this token: '+marker,max_tokens=96,expires=int(time.time())+90)
            approval=hashlib.sha256(wire(['orange-owned-text-v1',question])).hexdigest()
            receipt=call('submit',wire(dict(question=question,approval=approval)).decode())
            deadline=time.monotonic()+145
            while True:
                assert receipt['approval']==approval and receipt['id']==question['id']
                if receipt['phase']=='completed':break
                assert receipt['phase']=='running' and time.monotonic()<deadline
                time.sleep(.6)
                receipt=call('get',question['id'])
            assert marker in receipt['result']
            assert call('forget',question['id'])['phase']=='deleted'
            remote.stdin.write(b'done\n')
            remote.stdin.flush()
            assert receive(remote,60)==b'GPU_IDLE preserved=true retained=0 grants_released=1'
            assert remote.wait(timeout=8)==0
            assert decision('revoke')=='revoked'
            print('NETWORK_UBUNTU hosts=2 transport=iroh-relay-over-ssh model=9B submissions=1 retained=0 gpu=idle originalPeersPreserved=true')


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('--host',required=True)
    parser.add_argument('--socket',required=True,type=Path)
    parser.add_argument('--linux',required=True,type=Path)
    opts=parser.parse_args()
    assert opts.socket.is_socket() and opts.socket.stat().st_uid==os.getuid()
    assert re.fullmatch('[a-z0-9_-]+@[A-Za-z0-9.-]+',opts.host)
    os.umask(0o077)
    ssh=['ssh','-T','-F','/dev/null','-S',str(opts.socket),'-o','BatchMode=yes','-o','StrictHostKeyChecking=yes','-o','ForwardAgent=no']
    cmd=shlex.join(['python3','-I','-u','-c',REMOTE,RELEASE,NODE,NINE])
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-net-ubuntu-') as tmp:
        with subprocess.Popen([*ssh,opts.host,cmd],stdin=subprocess.PIPE,stdout=subprocess.PIPE) as proc:
            try:exercise(Path(tmp),opts.host,ssh,proc,opts.linux,ROOT/'target/debug')
            finally:
                proc.stdin.close()
                proc.wait(timeout=55)
