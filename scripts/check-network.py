"""Real isolated CPU node + authenticated relayed control and inference.
No external network, user profile, or credential in argv. Ephemeral keys only.
"""
import argparse
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import runpy
import selectors
import signal
import socket
import sqlite3
from urllib.parse import urlsplit
import subprocess
import tempfile
import time

from local_test_model_memory import check_budget, weight_slot

ROOT = Path(__file__).resolve().parents[1]
owned = runpy.run_path(str(ROOT / 'scripts/check-owned-node.py'))
wire = owned['wire']


@contextmanager
def serving(*args,with_process=False):
    with subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE) as proc:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(proc.stdout, selectors.EVENT_READ)
                assert ready.select(16), 'startup timeout'
            greeting = proc.stdout.readline(180).decode().strip()
            assert greeting and proc.poll() is None, 'failed to start test endpoint'
            yield (greeting,proc) if with_process else greeting
        finally:
            if proc.poll() is None:
                proc.send_signal(signal.SIGINT)
            assert proc.wait(timeout=12) in (0, -signal.SIGINT)


def exercise(base, runtime, binaries):
    model = owned['MODEL']
    manifest = json.loads((runtime / 'build.json').read_bytes())
    assert manifest['model_sha256'] == model and manifest['gpu_enabled'] is False
    worker = binaries / 'orange-personal-node'
    control = binaries / 'network-coordinator'
    adapter = binaries / 'examples/owned-link'
    coord, node, client, origin = (base / name for name in ['coordinator','node','client','origin'])
    for folder in [coord,node,client,origin]:
        folder.mkdir(mode=0o700)
    authority, provider, consumer = [
        subprocess.check_output([control, 'keygen', folder], text=True).strip()
        for folder in [coord,node,client]
    ]
    binding = base / 'binding.json'
    binding.write_bytes(subprocess.check_output([control,'propose',coord,consumer,provider]))
    cfg = dict(bind='127.0.0.1:0', allow_private_lan=False,
               executable=str(runtime/'build/bin/llama-server'),
               executable_sha256=manifest['executable_sha256'],model=str(runtime/(model+'.gguf')))
    (origin/'config.json').write_bytes(wire(cfg))
    with owned['running'](worker,origin,cfg) as (offer,send):
        peer,key=owned['pair'](send,offer)
        (node/'target.json').write_bytes(wire(dict(
            binding=json.loads(binding.read_bytes()),peer=peer,key=key,device=offer['device'],
            cert_hex=offer['cert_hex'],endpoint=offer['endpoint'])))
        with ExitStack() as life:
            def start(*ports):
                return life.enter_context(serving(control,'managed',coord,binding,'300',*ports,with_process=True))
            def usage():
                return json.loads(subprocess.check_output([control,'traffic',coord,binding],timeout=6))
            url,managed=start()
            assert url.startswith('http://127.0.0.1:')
            args=[url,authority,binding]
            def action(op,folder,other):
                return json.loads(subprocess.check_output([control,op,folder,*args,other],timeout=25))['state']
            def call(op,payload='',refused=False,*,direct=None):
                request=wire(dict(operation=op,payload=payload))
                route=[] if direct is None else ['127.0.0.1',direct]
                r=subprocess.run([adapter,'call',client,*args,*route],input=request,capture_output=True,timeout=45)
                if refused:
                    assert r.returncode!=0 and b'Rejected' in r.stderr, (op,r.returncode,r.stderr[:100])
                    return
                assert r.returncode==0, (op,r.returncode,r.stderr[:100])
                return json.loads(r.stdout)
            assert action('approve',client,provider)=='pending'
            call('describe',refused=True)
            assert action('approve',node,consumer)=='ready'
            with serving(adapter,'serve',node,*args,'127.0.0.1','127.0.0.1') as opened:
                greeting,target=opened.split(' ')
                assert greeting=='READY' and target.startswith('127.0.0.1:') and 1024<=int(target.split(':')[1])<=65535
                status=call('describe')
                assert status['peer']==peer and status['device']==offer['device']
                assert call('models')==[status]
                assert call('models',direct=target)==[status]
                assert call('readiness')['state']=='idle'
                print('NETWORK_PAIR mutual=true scope=owned-only models=1 path=relay',flush=True)
                marker='ORANGE_NETWORK_503'
                task=owned['question'](offer,peer,'Repeat this exact verification token without commentary: '+marker)
                call('submit',wire(dict(task,approval='0'*64)).decode(),refused=True)
                call('get','../pair',refused=True)
                # New caller process and connection for every request, including recovery.
                uid=task['question']['id']
                proof=task['approval']
                first=call('submit',wire(task).decode(),direct=target)
                assert first['approval']==proof and first['id']==uid
                # Lose both the relay and authority process after acceptance.
                # Use only the original identity, port, and read operation.
                restart=time.monotonic()
                managed.send_signal(signal.SIGINT)
                assert managed.wait(timeout=12)==0
                prior=usage()
                assert prior['limit_bytes']==268435456 and prior['reserved_bytes']>0
                port=urlsplit(url).port
                with socket.socket() as blocked:
                    blocked.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
                    blocked.bind(('127.0.0.1',port))
                    blocked.listen()
                    refused=subprocess.run([control,'managed',coord,binding,'3',str(port)],capture_output=True,timeout=8)
                    assert refused.returncode!=0 and not refused.stdout
                conflict=subprocess.run([control,'managed',coord,binding,'5',str(port),'65536'],capture_output=True,timeout=10)
                assert conflict.returncode!=0 and not conflict.stdout and usage()==prior
                same,managed=start(str(port))
                assert url==same
                until=time.monotonic()+145
                while time.monotonic()<until:
                    answer=call('get',uid)
                    assert answer['approval']==proof and answer['id']==uid and answer['peer']==peer
                    if answer['phase']!='running':
                        break
                    time.sleep(.3)
                assert answer['phase']=='completed' and marker in answer['result']
                print('NETWORK_RESTART samePort=true occupiedPort=denied originalOnly=true recoveryMs='+str(int((time.monotonic()-restart)*1000)),flush=True)
                assert call('get',uid,direct=target)==answer
                assert call('forget',uid)['phase']=='deleted'
                print('NETWORK_SWITCH directSubmit=1 relayRead=true directRead=true sameReceipt=true route=loopback',flush=True)
                start=time.monotonic()
                assert action('revoke',client,provider)=='revoked'
                assert managed.wait(timeout=5)==0
                closed_ms=int((time.monotonic()-start)*1000)
                final=usage()
                assert final['limit_bytes']==prior['limit_bytes']
                assert final['reserved_bytes']>prior['reserved_bytes'] and final['unreserved_bytes']+final['reserved_bytes']==final['limit_bytes']
                print('NETWORK_TRAFFIC persisted=true limit_change=denied before=%d after=%d'%(prior['reserved_bytes'],final['reserved_bytes']),flush=True)
                with socket.socket() as check:
                    check.settimeout(1)
                    assert check.connect_ex(('127.0.0.1',urlsplit(url).port))!=0
                denied=subprocess.run([control,'managed',coord,binding,'300'],capture_output=True,timeout=5)
                assert denied.returncode!=0 and b'binding unavailable' in denied.stderr
                print(f'NETWORK_REVOKE relay_process=exited socket=closed restart=denied elapsed_ms={closed_ms}',flush=True)
                with sqlite3.connect((origin/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    assert db.execute('select id,state,answer from tasks').fetchall()==[(uid,'deleted',None)]
                assert send('GET','device',200,key)==status
                send('DELETE','device',204,key)
                print('NETWORK_MODEL real=0.5B submissions=1 freshClientRead=true revoked=true answers=0',flush=True)


if __name__=='__main__':
    if not __debug__:
        raise RuntimeError('Assertions required')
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
            dir='/private/tmp' if Path('/private/tmp').is_dir() else '/tmp',prefix='oa-net-model-') as temp:
        exercise(Path(temp),runtime,opts.bin.resolve(strict=True))
