"""Native Flutter / personal LAN bootstrap / forced relay / one real answer.
Only a fixed local TLS service is reachable during bootstrap. Remove the TLS
path before activating Orange Network. No browser, remote daemon or cloud API.
"""
import argparse
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import runpy
import select
import signal
import socket
import socketserver
import sqlite3
import subprocess
import tempfile
import threading
import time
from urllib.parse import urlsplit

from local_test_model_memory import check_budget,weight_slot

ROOT=Path(__file__).resolve().parents[1]
lib=runpy.run_path(str(ROOT/'scripts/check-network.py'))
owned,serving,wire=lib['owned'],lib['serving'],lib['wire']


@contextmanager
def bootstrap(endpoint):
    url=urlsplit(endpoint)
    assert url.scheme=='https' and url.hostname=='127.0.0.1' and url.port>=1024
    class PairOnly(socketserver.BaseRequestHandler):
        def handle(self):
            with socket.create_connection(('127.0.0.1',url.port),timeout=8) as origin:
                peers={self.request:origin,origin:self.request}
                while True:
                    ready,_,_=select.select(list(peers),[],[],10)
                    if not ready:return
                    for src in ready:
                        data=src.recv(16384)
                        if not data:return
                        peers[src].sendall(data)
    with socketserver.ThreadingTCPServer(('127.0.0.1',0),PairOnly) as server:
        thread=threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield server.server_address[1]
        finally:
            server.shutdown()
            thread.join(timeout=10)
            assert not thread.is_alive()
    # No path to the HTTP service remains at the endpoint used by the app.
    with socket.socket() as probe:
        probe.settimeout(2)
        assert probe.connect_ex(server.server_address)!=0


def exercise(base,runtime,bins,desktop,bridge,direct,outage,receipt,adaptive=False):
    worker=bins/'orange-personal-node'
    ctl=bins/'network-coordinator'
    owner,authority=base/'provider',base/'control'
    for folder in (owner,authority):folder.mkdir(mode=0o700)
    def admin(*parts):
        return json.loads(subprocess.check_output([worker,'--control',owner,*parts],timeout=10))
    profile=json.loads((runtime/'build.json').read_bytes())
    assert profile['gpu_enabled'] is False and profile['model_sha256']==owned['MODEL']
    cfg=dict(bind='127.0.0.1:0',allow_private_lan=False,executable=str(runtime/'build/bin/llama-server'),
         executable_sha256=profile['executable_sha256'],model=str(runtime/(owned['MODEL']+'.gguf')))
    (owner/'config.json').write_bytes(wire(cfg))
    def signal_ui(name,value):
        pending=base/(name+'.tmp')
        pending.write_bytes(wire(value))
        pending.rename(base/name)
    def read(name,timeout=40):
        end=time.monotonic()+timeout
        path=base/name
        while not path.exists():
            if ui.poll() is not None or time.monotonic()>=end:raise RuntimeError('No Flutter acknowledgement: '+name)
            time.sleep(.08)
        return json.loads(path.read_bytes())
    env=dict(os.environ,ORANGE_LINK_TRIAL=str(base),ORANGE_LINK_LIB=str(bridge),ORANGE_LINK_OUTAGE="1" if outage else "0")
    env["ORANGE_LINK_DIRECT"]="1" if direct else "0"
    env["ORANGE_LINK_ADAPTIVE"]="1" if adaptive else "0"
    env["ORANGE_LINK_RECEIPT"]="1" if receipt else "0"
    sdk=json.loads((desktop/'config/flutter.lock.json').read_bytes())
    flutter=desktop/'.local/toolchains'/('flutter-'+sdk['version'])/'flutter/bin/flutter'
    env.update(PUB_CACHE=str(desktop/'.local/pub-cache'),CARGO_NET_OFFLINE='true',FLUTTER_SUPPRESS_ANALYTICS='true')
    cmd=[flutter,'--suppress-analytics','--no-version-check','test','--no-pub','-r','expanded','acceptance/network_link_test.dart']
    with subprocess.Popen(cmd,cwd=desktop/'apps/desktop',env=env,start_new_session=True) as ui:
        try:
            read('ready',1200)
            with ExitStack() as stack,owned['running'](worker,owner,cfg) as (offer,_):
                with bootstrap(offer['endpoint']) as port:
                    admin('network-open')
                    signal_ui('offer',dict(offer,endpoint=f'https://127.0.0.1:{port}'))
                    request=read('request')
                    record,=admin('network-status')['bindings']
                    registration=record['registration']
                    assert registration==dict(request_id=request['id'],caller=request['caller'],peer=request['peer'],device=offer['device'])
                    coordinator=subprocess.check_output([ctl,'keygen',authority],text=True).strip()
                    binding=base/'tuple.json'
                    binding.write_bytes(subprocess.check_output([ctl,'propose',authority,request['caller'],record['node']]))
                    managed=stack.enter_context(serving(ctl,'managed',authority,binding,'360',with_process=True))
                    url,process=managed
                    route=dict(coordinator=coordinator,relay=url,binding=json.loads(binding.read_bytes()))
                    if direct or adaptive:
                        route["adaptive" if adaptive else "direct"]=dict(caller="127.0.0.1",node="127.0.0.1")
                    pending=base/'pending.json'
                    exported=admin('network-export',request['id'])
                    assert exported==record and exported['state']=='pending'
                    pending.write_bytes(wire(exported))
                    offer_args=[ctl,'offer',authority,binding,pending]
                    def rejected(*params):
                        result=subprocess.run([*offer_args,*params],timeout=8,capture_output=True)
                        assert result.returncode!=0 and not result.stdout
                    rejected('http://unapproved.invalid/')
                    rejected(url,'127.0.0.1','192.168.1.20')
                    rejected(url,'127.0.0.1')
                    # The operator may supply an existing trusted TLS ingress.
                    # Only render this fixture. Never connect to it.
                    tls='https://relay.example.invalid/'
                    example=json.loads(subprocess.check_output([*offer_args,tls],timeout=8))
                    assert example['route']['relay']==tls and 'direct' not in example['route']
                    pending.write_bytes(wire(dict(exported,expires=1)))
                    rejected(url)
                    pending.write_bytes(wire(dict(exported,node=request['caller'])))
                    rejected(url)
                    pending.write_bytes(wire(exported))
                    ips=['127.0.0.1','127.0.0.1'] if direct or adaptive else []
                    if adaptive:
                        ips.insert(0,'--adaptive')
                        rejected(url,'--adaptive','0.0.0.0','127.0.0.1')
                        rejected(url,'--adaptive','10.0.0.2','10.0.0.3')
                    approval=json.loads(subprocess.check_output([*offer_args,url,*ips],timeout=8))
                    assert approval==dict(registration=registration,route=route)
                    print('NETWORK_OFFER pending=true tls_rendered=true expired=denied wrong_node=denied invalid_route=denied',flush=True)
                    (owner/f"network-{request['id']}.json").write_bytes(wire(approval))
                    if adaptive:
                        denied=subprocess.run([worker,'--control',owner,'network-approve',request['id']],capture_output=True,timeout=10)
                        assert denied.returncode!=0 and not denied.stdout
                    assert admin('network-approve-adaptive' if adaptive else 'network-approve',request['id'])['approved']==request['id']
                    signal_ui('approved',True)
                    read('reviewed')
                signal_ui('cut',True)
                def reserved():
                    return json.loads(subprocess.check_output([ctl,'traffic',authority,binding],timeout=8))['reserved_bytes']
                if outage:
                    read('read-begin',70)
                    before=reserved()
                    signal_ui('read-go',True)
                    read('read-end',65)
                    delta=reserved()-before
                    assert 0<=delta<=16*1024*1024
                    print(f'NETWORK_DESKTOP_READS count=16 additional_reserved_bytes={delta}',flush=True)
                    signal_ui('read-checked',True)
                    # Pause only this fixture's child after the answer is erased.
                    # The TLS passage is gone, so withdrawal must stay pending
                    # locally until an explicit retry can reach the same relay.
                    read('before-outage',210)
                    process.send_signal(signal.SIGSTOP)
                    try:
                        signal_ui('offline',True)
                        read('blocked',60)
                        if receipt:
                            # A private operator withdraws while the data relay is
                            # unreachable. Never resume the old route to import proof.
                            rid=request['id']
                            assert admin('network-revoke',rid)['blocked']==rid
                            claim=[ctl,'receipt',authority,binding]
                            empty=subprocess.run(claim,capture_output=True,timeout=8)
                            assert empty.returncode!=0 and not empty.stdout
                            b=route['binding']
                            subprocess.run([ctl,'retire',authority,binding,b['caller'],b['node']],
                                           stdout=subprocess.DEVNULL,check=True,timeout=8)
                    finally:
                        process.send_signal(signal.SIGCONT)
                    if receipt:
                        assert process.wait(timeout=15)==0
                        proof=subprocess.check_output(claim,timeout=8,text=True).strip()
                        assert proof.startswith('ow1.') and len(proof)==132
                        file=owner/f'network-{rid}.receipt'
                        file.write_text(proof[:-1]+('0' if proof[-1]!='0' else '1'))
                        bad=subprocess.run([worker,'--control',owner,'network-confirm',rid],
                                           capture_output=True,timeout=8)
                        assert bad.returncode!=0
                        row,=admin('network-status')['bindings']
                        assert row['state']=='revoking'
                        file.write_text(proof+'\n')
                        assert admin('network-confirm',rid)['withdrawn']==rid
                        assert not admin('network-status')['bindings']
                        signal_ui('proof',proof)
                    signal_ui('online',True)
                job=read('finished',65 if outage else 210)
                assert ui.wait(timeout=35)==0
                assert process.wait(timeout=15)==0
                rejected(url)
                expected=route['binding']
                with sqlite3.connect((authority/'bindings.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                    row=db.execute('SELECT epoch,revoked,presence,live_until FROM bindings WHERE id=? AND caller=? AND node=?',
                                   (expected['id'],expected['caller'],expected['node'])).fetchone()
                    assert row==(expected['epoch']+1,1,None,0),row
                    assert db.execute('SELECT count(*) FROM permits').fetchone()==(0,)
                print('NETWORK_WITHDRAWAL', 'offline_proof' if receipt else 'recovered' if outage else 'first_attempt',
                      'revoked=true live=false permits=0',flush=True)
                assert admin('status')['peers']==[request['peer']]
                totals=admin('network-status')['path_totals']
                assert totals['direct_submit']==int(direct) and totals['relay_submit']==int(not direct and not adaptive),totals
                assert totals['adaptive_submit']==int(adaptive) and (totals['adaptive_get']>0)==adaptive,totals
                assert (totals['relay_get']>0)==(not adaptive) and (totals['direct_get']>0)==direct,totals
                print('NETWORK_NATIVE_PATHS',json.dumps(totals,sort_keys=True),flush=True)
                admin('revoke',request['peer'])
            with sqlite3.connect((owner/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert db.execute('SELECT id,state,answer FROM tasks').fetchall()==[(job,'deleted',None)]
            print(f'NETWORK_DESKTOP native=true bootstrap_removed=true relay_only={str(not direct and not adaptive).lower()} adaptive={str(adaptive).lower()} restart=true jobs=1 revoked=true lost_route_retry={str(outage).lower()} retained=0',flush=True)
        finally:
            if ui.poll() is None:
                os.killpg(ui.pid,signal.SIGTERM)
                try:ui.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    os.killpg(ui.pid,signal.SIGKILL)
                    ui.wait(timeout=8)

if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    for name in ['runtime','desktop','bridge']:
        parser.add_argument('--'+name,required=True,type=Path)
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--offline-receipt',action='store_true',help='Verify durable withdrawal without a live relay')
    mode.add_argument('--online-withdrawal',action='store_true',
                        help='Require a first-attempt withdrawal while the relay stays healthy')
    transport=parser.add_mutually_exclusive_group()
    transport.add_argument('--adaptive',action='store_true',help='Jointly approved automatic QUIC route on loopback')
    transport.add_argument('--direct',action='store_true',help='Private localhost UDP submit, relay recovery, direct read')
    parser.add_argument('--bin',type=Path,default=ROOT/'target/debug')
    opts=parser.parse_args()
    runtime=opts.runtime.resolve(strict=True)
    lock=json.loads((ROOT/'config/local-model.lock.json').read_bytes())['model']
    assert lock['sha256']==owned['MODEL']
    check_budget(lock)
    os.umask(0o077)
    with weight_slot(runtime/(owned['MODEL']+'.gguf'),lock),tempfile.TemporaryDirectory(
            dir='/private/tmp' if Path('/private/tmp').is_dir() else '/tmp',prefix='oa-link-ui-') as temp:
        exercise(Path(temp),runtime,opts.bin.resolve(strict=True),opts.desktop.resolve(strict=True),opts.bridge.resolve(strict=True),opts.direct,not opts.online_withdrawal,opts.offline_receipt,opts.adaptive)
