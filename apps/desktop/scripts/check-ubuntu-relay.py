#!/usr/bin/env python3.12
"""Pinned desktop bridge and an uninstalled Linux personal node.
SSH carries the isolated loopback bootstrap until registration, then only
the private relay. Optional direct data uses only the verified private SSH pair.
No deployed peer, user task, public address or model
download is used or changed. This is not an off-LAN acceptance report.
"""
from contextlib import contextmanager,ExitStack
from pathlib import Path
import argparse,hashlib,ipaddress,json,os,re,select,shlex,signal,socket,sqlite3,subprocess,tempfile,time
ROOT=Path(__file__).resolve().parents[1]
NINE='02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d'
REMOTE=r"""
import os,sys,json,subprocess,sqlite3,hashlib,signal,tempfile,select
from pathlib import Path
from urllib.parse import urlsplit
os.umask(0o077)
release,digest,nine,size,handoff,mode=sys.argv[1:]
assert mode in ('direct','adaptive','relay')
direct=mode=='direct'
adaptive=mode=='adaptive'
size=int(size)
assert 0<=size<=268435456
parent=Path.home()/'.local/share'
live=parent/'orange-personal'
releases=parent/'orange-agent-dev/releases'
if not size:
    matches=[p for p in releases.iterdir() if p.name.startswith(release)]
    kit,=matches
    assert kit.resolve()==kit and kit.stat().st_uid==os.getuid()
    node=kit/'node'
    assert hashlib.sha256(node.read_bytes()).hexdigest()==digest
    manifest=json.loads((kit/'app/release.json').read_bytes())
    assert manifest['id']==kit.name
def idle():
    v=json.loads(subprocess.check_output([live/'node','--control',live/'state','status'],timeout=6))
    free=subprocess.check_output(['nvidia-smi','--query-gpu=memory.free','--format=csv,noheader,nounits'],timeout=6,text=True)
    assert int(free.splitlines()[0])>=10500 and not v['quarantined'] and not v['paused'] and not v.get('active')
    return v
def send(v):
    print(json.dumps(v),flush=True)
def receive(limit=120):
    assert select.select([sys.stdin],[],[],limit)[0]
    return json.loads(sys.stdin.readline(8192))
prior=idle()
cfg=json.loads((live/'config.json').read_bytes())
cfg.update(bind='127.0.0.1:0',allow_private_lan=False,model_id='qwen3.5-9b',
    model='/var/snap/ollama/common/models/blobs/sha256-'+nine)
cfg['nvidia']['min_free_mib']=max(cfg['nvidia']['min_free_mib'],10500)
with tempfile.TemporaryDirectory(prefix='oa-link-',dir='/tmp') as temp:
    state=Path(temp)
    runtime_lock=Path('/run/user')/str(os.getuid())/'orange-question.lock'
    if size:
        send('ready-for-node')
        data=sys.stdin.buffer.read(size)
        assert len(data)==size and hashlib.sha256(data).hexdigest()==digest
        node=state/'node'
        node.write_bytes(data)
        node.chmod(0o700)
        del data
        idle()
    def owner(*parts):
        return json.loads(subprocess.check_output([node,'--control',state,*parts],timeout=8))
    (state/'config.json').write_text(json.dumps(cfg))
    with subprocess.Popen([node,state/'config.json',state,'--pair'],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE) as p:
        try:
            assert select.select([p.stdout],[],[],55)[0]
            info=json.loads(p.stdout.readline())
            offer=json.loads((state/'pair.json').read_bytes())
            assert offer['device']==info['device'] and offer['model_sha256']==nine
            assert urlsplit(offer['endpoint']).hostname=='127.0.0.1'
            owner('network-open')
            send(offer)
            assert receive()=='pending'
            registration,=owner('network-status')['bindings']
            if direct or adaptive:
                assert size and owner('network-export',registration['registration']['request_id'])==registration
            send(registration)
            route=receive()
            if direct:
                caller_ip,_,node_ip,_=os.environ['SSH_CONNECTION'].split()
                assert route.get('direct')==dict(caller=caller_ip,node=node_ip)
            else:
                assert 'direct' not in route
            if adaptive:
                assert route.get('adaptive')==dict(caller='127.0.0.1',node='127.0.0.1')
            else:
                assert 'adaptive' not in route
            req=registration['registration']
            assert route['relay'].startswith('http://127.0.0.1:') and req['device']==info['device']
            approval=dict(registration=req,route=route)
            (state/('network-'+req['request_id']+'.json')).write_text(json.dumps(approval))
            idle()
            if adaptive:
                denied=subprocess.run([node,'--control',state,'network-approve',req['request_id']],
                                      capture_output=True,timeout=8)
                assert denied.returncode and not denied.stdout
            command='network-approve-adaptive' if adaptive else 'network-approve'
            assert owner(command,req['request_id'])['approved']==req['request_id']
            send('approved')
            seen=False
            waiting=False
            started=None
            handoff_ms=None
            if size:
                # Observe only this worker's grant and the account-wide
                # marker. Never retain the engine identity or the prompt.
                import time
                until=time.monotonic()+215
                while not select.select([sys.stdin],[],[],.08)[0]:
                    assert time.monotonic()<until
                    if seen or not runtime_lock.exists():continue
                    try:
                        marker=json.loads(runtime_lock.read_bytes())
                    except ValueError:
                        continue
                    with sqlite3.connect((state/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                        if handoff=='yes' and not waiting:
                            with sqlite3.connect((state/'node.sqlite').as_uri()+'?mode=ro',uri=True) as tasks:
                                waiting=tasks.execute("SELECT count(*) FROM tasks WHERE state='waiting_gpu'").fetchone()==(1,)
                            if waiting:
                                assert db.execute("SELECT count(*) FROM grants").fetchone()==(0,)
                                started=time.monotonic()
                        seen=(marker['free_mib']>=10500 and db.execute(
                            "SELECT count(*) FROM grants WHERE grant_id=? AND state='running'",
                            (marker['grant'],)).fetchone()==(1,))
                        if seen and started is not None:
                            handoff_ms=round(1000*(time.monotonic()-started))
            job=receive(230)
            assert owner('status')['peers']==[req['peer']]
            totals=owner('network-status').get('path_totals')
            if adaptive:
                assert totals['adaptive_submit']==1 and totals['adaptive_get']>0
                assert not any(totals[name] for name in ('direct_get','direct_submit','relay_get','relay_submit'))
            elif direct:
                assert totals['direct_submit']==1 and not totals['relay_submit']
                assert totals['direct_get'] and totals['relay_get']
            elif totals:
                assert totals['relay_submit']==1 and not totals['direct_submit'] and totals['relay_get']
            owner('revoke',req['peer'])
        finally:
            if p.poll() is None:p.send_signal(signal.SIGINT)
            try:p.wait(timeout=50)
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait(timeout=5)
                raise
        assert p.returncode==0
    with sqlite3.connect((state/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT id,state,answer FROM tasks').fetchall()==[(job,'deleted',None)]
    with sqlite3.connect((state/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT state FROM slots').fetchall()==[('idle',)]
        assert db.execute('SELECT state FROM grants').fetchall()==[('released',)]
    if size:
        assert seen and runtime_lock.stat().st_size==0
        if handoff=='yes':
            assert waiting and handoff_ms is not None and 0<handoff_ms<31000
    receipt=json.loads((state/'engine/process.json').read_bytes())
    assert receipt['model_sha256']==nine and receipt['phase']=='stopped' and receipt['cpu_only'] is False
after=idle()
assert after['peers']==prior['peers'] and after['device']==prior['device']
send(dict(release=release if size else kit.name,node=digest,version=None if size else manifest['version'],
          gpu='released',paths=totals,handoff_ms=handoff_ms,marker_verified=seen if size else None,retained=0,originalPeersPreserved=True))
"""

def receive(p,timeout=55):
    if not select.select([p.stdout],[],[],timeout)[0]:raise TimeoutError('private test endpoint')
    data=p.stdout.readline(16384)
    if not data:raise RuntimeError('Private test endpoint stopped')
    return data

def send(p,obj):
    p.stdin.write(json.dumps(obj).encode()+b'\n')
    p.stdin.flush()


# Keep the SSH multiplex request small. The test source travels on stdin,
# separately from the binary and the subsequent control messages.
LAB_LOADER = """
import hashlib,os,runpy,sys,tempfile
from pathlib import Path
size,digest=sys.argv[1:3]
if not 0<int(size)<=65536:
    raise ValueError('Unexpected lab module length')
source=sys.stdin.buffer.read(int(size))
if len(source)!=int(size) or hashlib.sha256(source).hexdigest()!=digest:
    raise ValueError('Incomplete lab module')
os.umask(0o077)
with tempfile.TemporaryDirectory(prefix='oa-gateway-',dir='/tmp') as tmp:
    module=Path(tmp)/'ubuntu_relay_lab.py'
    module.write_bytes(source)
    sys.argv=[str(module),*sys.argv[3:]]
    runpy.run_path(str(module),run_name='__main__')
"""

@contextmanager
def tunnel(ssh,host,kind,listen,target):
    spec=[kind,f'127.0.0.1:{listen}:127.0.0.1:{target}',host]
    subprocess.run([*ssh,'-O','forward',*spec],check=True,timeout=10)
    try:yield
    finally:subprocess.run([*ssh,'-O','cancel',*spec],check=True,timeout=10)


class UbuntuLab:
    """One private control channel, distinct from the application data path."""

    def __init__(self, args, ssh):
        path = args.coordinator
        if path.is_symlink() or not path.is_file() or not 0 < path.stat().st_size <= 128*1024*1024:
            raise ValueError('Expected a regular, bounded Linux coordinator')
        self.binary = path.read_bytes()
        self.digest = args.simulate_wan
        if not self.binary.startswith(b'\x7fELF') or hashlib.sha256(self.binary).hexdigest() != self.digest:
            raise ValueError('Wrong Linux coordinator artifact')
        self.source = Path(__file__).with_name('ubuntu_relay_lab.py').read_bytes()
        self.mode = 'adaptive' if args.adaptive else 'relay'
        self.command = [*ssh, args.host, shlex.join(['python3','-IBu','-c',LAB_LOADER,
                        str(len(self.source)), hashlib.sha256(self.source).hexdigest(),
                        str(len(self.binary)), self.digest, str(args.delay_ms), self.mode])]

    @contextmanager
    def connect(self):
        with subprocess.Popen(self.command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as proc:
            self.process = proc
            try:
                proc.stdin.write(self.source)
                proc.stdin.flush()
                assert self.reply() == 'ready-for-coordinator'
                proc.stdin.write(self.binary)
                proc.stdin.flush()
                assert self.reply() == 'ready-for-pending'
                yield self
            finally:
                proc.stdin.close()
                proc.wait(timeout=25)

    def reply(self):
        return json.loads(receive(self.process, 50))

    def provision(self, status):
        from urllib.parse import urlsplit
        send(self.process, status)
        ready = self.reply()
        approval = ready['approval']
        assert approval['registration'] == status['registration']
        route = approval['route']
        addr = urlsplit(route['relay'])
        assert addr.hostname == '127.0.0.1' and addr.scheme == 'http' and 1024 <= addr.port <= 65535
        assert 'direct' not in route
        if self.mode == 'adaptive':
            assert route.get('adaptive') == dict(caller='127.0.0.1',node='127.0.0.1')
        else:
            assert 'adaptive' not in route
        assert route['binding']['node'] == status['node']
        assert route['binding']['caller'] == status['registration']['caller']
        ingress = ready['ingress']
        assert type(ingress) is int and 1024 <= ingress <= 65535 and ingress != addr.port
        return route, addr.port, ingress

    def command_reply(self, name):
        self.process.stdin.write(name.encode() + b'\n')
        self.process.stdin.flush()
        return self.reply()

    def interrupt(self, event, publish):
        job = event('lab-submitted', 150)
        assert self.command_reply('cut') == 'blocked'
        publish('lab-cut', True)
        assert event('lab-offline', 60) == job
        assert self.command_reply('restore') == 'restored'
        publish('lab-restored', True)
        return job

    def finish(self):
        metrics = self.command_reply('finish')
        assert self.process.wait(timeout=15) == 0
        assert metrics['mode'] == self.mode and metrics['coordinator'] == self.digest
        assert metrics['revoked'] and not metrics['permits']
        assert all(metrics[k] > 0 for k in ('interrupted','rejected','reconnected','forwarded_bytes'))
        print('NETWORK_UBUNTU_LAB '+json.dumps(metrics,sort_keys=True),flush=True)


def run(args,work):
    from urllib.parse import urlsplit
    env=dict(os.environ,ORANGE_LINK_TRIAL=str(work),ORANGE_LINK_OUTAGE='0',ORANGE_LINK_LIB=str(args.bridge.resolve(strict=True)))
    env.update(ORANGE_LINK_DIRECT='1' if args.private_direct else '0',ORANGE_LINK_RECEIPT='0',
               ORANGE_LINK_ADAPTIVE='1' if args.adaptive else '0')
    env['ORANGE_WAN_LAB']='1' if args.simulate_wan else '0'
    if args.gpu_handoff:
        folder=args.gpu_handoff
        assert args.node and folder.resolve()==folder and folder.parent==Path('/private/tmp')
        assert folder.name.startswith('oa-handoff-') and folder.is_dir()
        assert folder.stat().st_uid==os.getuid() and not folder.stat().st_mode&0o077
        assert not any(folder.iterdir())
        env['ORANGE_OWNER_HANDOFF']='1'
    else:
        env.pop('ORANGE_OWNER_HANDOFF',None)
    def publish(name,value):
        pending=work/(name+'.tmp')
        pending.write_text(json.dumps(value))
        pending.rename(work/name)
    def event(name,limit=45):
        deadline=time.monotonic()+limit
        while not (work/name).exists():
            if ui.poll() is not None or time.monotonic()>deadline:
                raise RuntimeError('Missing desktop barrier: '+name)
            time.sleep(.06)
        return json.loads((work/name).read_bytes())
    ssh=['ssh','-T','-F','/dev/null','-S',str(args.socket),'-o','BatchMode=yes','-o','StrictHostKeyChecking=yes','-o','ForwardAgent=no']
    data=b''
    if args.node:
        assert args.node.is_file() and not args.node.is_symlink() and args.node.name=='orange-personal-node'
        assert 0<args.node.stat().st_size<=268435456
        data=args.node.read_bytes()
        assert data.startswith(b'\x7fELF') and hashlib.sha256(data).hexdigest()==args.node_sha256
    mode='adaptive' if args.adaptive else 'direct' if args.private_direct else 'relay'
    program=shlex.join(['python3','-I','-u','-c',REMOTE,args.release or 'temporary-node',args.node_sha256,NINE,str(len(data)),'yes' if args.gpu_handoff else 'no',mode])
    subprocess.run([*ssh,'-O','check',args.host],check=True,timeout=6)
    ips=[]
    if args.private_direct:
        assert args.node, 'Private direct requires the disposable current node'
        session=subprocess.check_output([*ssh,args.host,'printf "%s" "$SSH_CONNECTION"'],text=True,timeout=8)
        caller,_,node,_=session.split()
        assert node==args.host.split('@')[1] and caller!=node
        group=ipaddress.IPv4Network(node+'/24',strict=False)
        assert any(group.subnet_of(ipaddress.IPv4Network(n)) for n in
                   ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16'))
        assert ipaddress.IPv4Address(caller) in group
        ips=[caller,node]
    command=['flutter','--suppress-analytics','--no-version-check','test','--no-pub','-r','expanded','acceptance/network_link_test.dart']
    with subprocess.Popen(command,cwd=ROOT/'apps/desktop',env=env,start_new_session=True) as ui:
        try:
            event('ready',1200)
            with ExitStack() as lifetime,subprocess.Popen([*ssh,args.host,program],stdin=subprocess.PIPE,stdout=subprocess.PIPE) as remote:
                try:
                    lab = None
                    if args.simulate_wan:
                        lab = lifetime.enter_context(UbuntuLab(args,ssh).connect())
                    if data:
                        assert json.loads(receive(remote,25))=='ready-for-node'
                        remote.stdin.write(data)
                        remote.stdin.flush()
                    offer=json.loads(receive(remote,85))
                    origin=urlsplit(offer['endpoint'])
                    assert origin.scheme=='https' and origin.hostname=='127.0.0.1' and origin.port>=1024 and offer['model_sha256']==NINE
                    with socket.socket() as s:
                        s.bind(('127.0.0.1',0))
                        port=s.getsockname()[1]
                    with tunnel(ssh,args.host,'-L',port,origin.port):
                        publish('offer',dict(offer,endpoint=f'https://127.0.0.1:{port}'))
                        req=event('request')
                        send(remote,'pending')
                        status=json.loads(receive(remote))
                        assert status['registration']==dict(peer=req['peer'],device=offer['device'],caller=req['caller'],request_id=req['id'])
                        if lab:
                            approved, local_port, ingress = lab.provision(status)
                            lifetime.enter_context(tunnel(ssh,args.host,'-L',local_port,ingress))
                        else:
                            authority=work/'authority'
                            authority.mkdir(mode=0o700)
                            ctl=args.coordinator.resolve(strict=True)
                            key=subprocess.check_output([ctl,'keygen',authority],text=True).strip()
                            binding=work/'binding.json'
                            binding.write_bytes(subprocess.check_output([ctl,'propose',authority,req['caller'],status['node']]))
                            process=lifetime.enter_context(subprocess.Popen([ctl,'managed',authority,binding,'360'],stdout=subprocess.PIPE))
                            def stop():
                                if process.poll() is None:process.send_signal(signal.SIGINT)
                                process.wait(timeout=12)
                            lifetime.callback(stop)
                            url=receive(process).decode().strip()
                            addr=urlsplit(url)
                            assert addr.hostname=='127.0.0.1' and addr.scheme=='http'
                            lifetime.enter_context(tunnel(ssh,args.host,'-R',addr.port,addr.port))
                            pending=work/'pending.json'
                            pending.write_text(json.dumps(status))
                            approval=json.loads(subprocess.check_output([ctl,'offer',authority,binding,pending,url,*ips],timeout=8))
                            assert approval['registration']==status['registration']
                            approved=approval['route']
                            assert approved['relay']==url and approved['coordinator']==key
                            assert approved['binding']==json.loads(binding.read_bytes())
                        send(remote,approved)
                        assert json.loads(receive(remote))=='approved'
                        publish('approved',True)
                        event('reviewed')
                    with socket.socket() as s:
                        s.settimeout(1)
                        assert s.connect_ex(('127.0.0.1',port))!=0
                    publish('cut',True)
                    if args.gpu_handoff:
                        event('owner-ready')
                        (folder/'owner-ready').touch(mode=0o600,exist_ok=False)
                        deadline=time.monotonic()+100
                        while not (folder/'worker-active').is_file():
                            if ui.poll() is not None or time.monotonic()>deadline:raise TimeoutError('shared grant unavailable')
                            time.sleep(.02)
                        publish('worker-active',True)
                    if lab:
                        original = lab.interrupt(event,publish)
                        result = event('finished',200)
                        assert result == original
                        lab.finish()
                    else:
                        try:
                            result=event('finished',200)
                        finally:
                            # Preserve only aggregate state if the final receipt is lost.
                            with sqlite3.connect((authority/'bindings.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                                record=db.execute("SELECT epoch,revoked,presence IS NOT NULL,live_until FROM bindings WHERE id=? AND caller=? AND node=?",
                                                  tuple(approved['binding'][k] for k in ('id','caller','node'))).fetchone()
                                permits=db.execute("SELECT count(*) FROM permits").fetchone()[0]
                            print('NETWORK_UBUNTU_STATE',json.dumps(dict(withdrawn=bool(record and record[1]),
                                  presence=bool(record and record[2]),permits=permits)),flush=True)
                        assert record==(approved['binding']['epoch']+1,1,0,0) and permits==0
                    send(remote,result)
                    # Verify physical shutdown independently of relay exit.
                    # Both are mandatory, but neither may hide the other.
                    evidence=json.loads(receive(remote,62))
                    assert remote.wait(timeout=8)==0
                    if args.gpu_handoff:
                        (folder/'owner-finished').touch(mode=0o600,exist_ok=False)
                        print('OWNER_HANDOFF verified_ms='+str(evidence['handoff_ms']),flush=True)
                    assert ui.wait(timeout=30)==0
                    if not lab:
                        assert process.wait(timeout=12)==0
                    print('NETWORK_UBUNTU_DESKTOP '+json.dumps(evidence,sort_keys=True),flush=True)
                finally:
                    remote.stdin.close()
                    remote.wait(timeout=65)
        finally:
            if ui.poll() is None:
                os.killpg(ui.pid,signal.SIGTERM)
                ui.wait(timeout=12)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for arg in ['socket','bridge','coordinator']:parser.add_argument('--'+arg,type=Path,required=True)
    parser.add_argument("--gpu-handoff",type=Path,help="Fresh private barrier folder shared with the isolated GPU order driver")
    mode=parser.add_mutually_exclusive_group(required=True)
    parser.add_argument('--private-direct',action='store_true',help='Enable one private same-/24 SSH pair for direct submission and relay recovery')
    mode.add_argument('--release')
    mode.add_argument('--node',type=Path,help='Transfer a locally built personal node into the temporary test directory only')
    for arg in ['node-sha256','host']:parser.add_argument('--'+arg,required=True)
    parser.add_argument('--simulate-wan', metavar='COORDINATOR_SHA256',
                        help='Run the pinned Linux coordinator and a caller-side fault gateway on Ubuntu')
    parser.add_argument('--delay-ms',type=int,default=35,help='Added delay per direction at the Ubuntu gateway')
    parser.add_argument('--adaptive',action='store_true',
                        help='With --simulate-wan, verify automatic relay selection when peer UDP is unreachable')
    opts=parser.parse_args()
    if opts.adaptive and not opts.simulate_wan:
        parser.error('--adaptive requires --simulate-wan on separate loopback interfaces')
    if opts.simulate_wan is not None and (
            not re.fullmatch('[0-9a-f]{64}',opts.simulate_wan) or not opts.node or opts.private_direct
            or opts.gpu_handoff or not 0 <= opts.delay_ms <= 250):
        parser.error('WAN simulation requires a temporary node, a pinned coordinator, no LAN direct mode and 0..250 ms delay')
    if not __debug__ or not (opts.socket.is_socket() and opts.socket.stat().st_uid==os.getuid()
        and (opts.node or re.fullmatch('[a-f0-9]{16,64}',opts.release)) and re.fullmatch('[a-f0-9]{64}',opts.node_sha256)
        and re.fullmatch('[a-z0-9_-]+@[A-Za-z0-9.-]+',opts.host)):raise ValueError('Private test inputs required')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='oa-link-ui-',dir='/private/tmp') as tmp:
        run(opts,Path(tmp))
