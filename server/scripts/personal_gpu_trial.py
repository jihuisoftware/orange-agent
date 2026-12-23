"""Launch only the pinned Linux test worker for one isolated personal order.

Called by the worker_sessions fixture. The temporary test CA stays on the
builder. Only an ephemeral test client key travels through the existing SSH
control connection. The server and model ports are not publicly exposed.
"""
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import time

# Large inline command strings can exceed the SSH multiplex socket limit.
# Send this fixture separately and validate its bytes before asking for
# credentials, worker artifacts or an execution grant.
LOADER = r"""
import hashlib,runpy,sys,tempfile,os
from pathlib import Path
os.umask(0o077)
size=int(sys.argv[1])
if not 0<size<=65536:raise ValueError("invalid fixture size")
data=sys.stdin.buffer.read(size)
if len(data)!=size or hashlib.sha256(data).hexdigest()!=sys.argv[2]:
    raise ValueError("incomplete fixture")
with tempfile.TemporaryDirectory(prefix="oa-gpu-test-",dir="/tmp") as scratch:
    program=Path(scratch)/"trial.py"
    program.write_bytes(data)
    runpy.run_path(str(program),run_name="__main__")
"""

REMOTE = r"""
import sys,os,hashlib,json,select,time,signal,tempfile,subprocess,sqlite3,fcntl,socket
from pathlib import Path
os.umask(0o077)
assert os.getuid()!=0 and sys.platform=='linux'
root=Path.home()/'.local/share/orange-personal'
marker=Path('/run/user')/str(os.getuid())/'orange-question.lock'
def observe():
    state=json.loads(subprocess.check_output([root/'node','--control',root/'state','status'],timeout=6))
    assert not state.get('active') and not state['paused'] and not state['quarantined']
    assert not marker.exists() or marker.stat().st_size==0
    assert not subprocess.check_output(['nvidia-smi','--query-compute-apps=pid','--format=csv,noheader,nounits'],timeout=6).strip()
    return state['peers']
def pin(path,expected):
    assert path.is_file() and not path.is_symlink()
    h=hashlib.sha256()
    with path.open('rb') as f:
        for block in iter(lambda:f.read(1048576),b''):h.update(block)
    assert h.hexdigest()==expected
def run(work):
    initial=observe()
    executable=root/'run-llama12'
    model=root/'qwen2.5-0.5b-instruct-q4_k_m.gguf'
    pin(executable,'cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47')
    pin(Path('/usr/local/lib/ollama/llama-server'),'234b05b2138264f8fb263c3205e85f4c290e8afe5067e280a4f6f90cdac5696b')
    pin(Path('/usr/local/lib/ollama/cuda_v12/libggml-cuda.so'),'245942cf8831559b210fe2c677c9f20c309e383c22dd419cd43dd37b528679a9')
    pin(model,'74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db')
    device=json.loads((root/'config.json').read_bytes())['nvidia']['uuid']
    print('ready',flush=True)
    args=json.loads(sys.stdin.buffer.readline(32768))
    assert 0<args['size']<268435456
    node=work/'orange-worker'
    node.write_bytes(sys.stdin.buffer.read(args['size']))
    pin(node,args['digest'])
    node.chmod(0o700)
    for name in ['ca.pem','client-aa.pem','client-aa.key']:
        (work/name).write_text(args[name])
    config=work/'config.json'
    storage=work/'worker'
    storage.mkdir(mode=0o700)
    config.write_text(json.dumps(dict(protocol=1,environment='development',state_directory=str(storage),
        endpoint='https://127.0.0.1:'+str(args['port'])+'/',server_name='localhost',server_ca=str(work/'ca.pem'),
        certificate=str(work/'client-aa.pem'),private_key=str(work/'client-aa.key'),node_id=args['node'],
        allow_remote_contribution=True,contribution={'mode':'manual'},commit_outputs=True,confirm_cleanup=True,
        profile_id=args['profile_id'],nvidia=dict(uuid=device,minimum_free_mib=4096,maximum_model_mib=3072,reserve_mib=1024),
        profile=dict(executable=str(executable),executable_sha256=hashlib.sha256(executable.read_bytes()).hexdigest(),
            model=str(model),model_bytes=model.stat().st_size,model_sha256=args['model'],model_version='model-test',
            context_tokens=4096,startup_timeout_seconds=120))))
    review=subprocess.check_output([node,'review-gpu',config],timeout=12)
    print(review.decode().strip(),flush=True)
    assert sys.stdin.buffer.readline(32)==b'run\n'
    assert observe()==initial
    journal=storage/'execution.sqlite'
    contention=args['contention']
    assert not (contention and args['recovery'])
    def check_waiter():
        # A separate, unarmed Worker with no route to the gateway. Do not
        # contend with a live user: observe only our own active grant.
        if not marker.exists() or not marker.stat().st_size:
            return False
        with sqlite3.connect((storage/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            active=db.execute("SELECT grant_id FROM grants WHERE state='running'").fetchall()
        if len(active)!=1 or json.loads(marker.read_bytes())['grant']!=active[0][0]:
            return False
        other=work/'waiting-worker'
        other.mkdir(mode=0o700)
        isolated=work/'waiting-config.json'
        settings=json.loads(config.read_bytes())
        with socket.socket() as unused:
            unused.bind(('127.0.0.1',0))  # reserve only, never listen
            settings.update(state_directory=str(other),endpoint='https://127.0.0.1:'+str(unused.getsockname()[1])+'/')
            isolated.write_text(json.dumps(settings))
            with subprocess.Popen([node,isolated],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,bufsize=0) as waiter:
                try:
                    assert select.select([waiter.stdout],[],[],5)[0]
                    event=json.loads(waiter.stdout.readline(4096))
                    assert event['state']=='gpu_waiting_for_account' and not event['cleanup_confirmed']
                    assert json.loads(marker.read_bytes())['grant']==active[0][0]
                finally:
                    if waiter.poll() is None:waiter.send_signal(signal.SIGINT)
                    waiter.wait(timeout=8)
                assert waiter.returncode==0
        with sqlite3.connect((other/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute('SELECT count(*) FROM grants').fetchone()==(0,)
        with sqlite3.connect((other/'execution.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute('SELECT count(*) FROM execution_commands').fetchone()==(0,)
        assert not (other/'model/process.json').exists()
        return True

    def attempt(inject=False,restarting=False):
        command=[node,config] if restarting else [node,config,'--allow-one']
        completed=False
        held=None
        waiting=None
        announced=False
        recovered=False
        with subprocess.Popen(command,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,bufsize=0) as proc:
            try:
                deadline=time.monotonic()+155
                while time.monotonic()<deadline and proc.poll() is None:
                    if args['waiter'] and waiting is None:
                        try:
                            if check_waiter():waiting=True
                        except Exception:
                            # Collect the original engine's cleanup first.
                            waiting=False
                    if args['handoff'] and not announced and marker.exists() and marker.stat().st_size:
                        try:
                            grant=json.loads(marker.read_bytes())['grant']
                        except ValueError:
                            continue
                        with sqlite3.connect((storage/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                            announced=db.execute("SELECT count(*) FROM grants WHERE state='running' AND grant_id=?",(grant,)).fetchone()==(1,)
                        if announced:
                            print('worker-active',flush=True)
                    watching=(args['waiter'] and waiting is None) or (args['handoff'] and not announced)
                    readable=select.select([proc.stdout,sys.stdin],[],[],.04 if watching else 1)[0]
                    if sys.stdin in readable:break
                    if proc.stdout not in readable:continue
                    line=proc.stdout.readline(4096)
                    if not line:break
                    event=json.loads(line)
                    if event['state']=='ready' and not restarting:
                        if inject:
                            assert journal.is_file() and not journal.is_symlink()
                            with sqlite3.connect(journal) as db:
                                db.execute("CREATE TRIGGER fixture_fail_receipt BEFORE INSERT ON cpu_cleanup_facts BEGIN SELECT RAISE(ABORT,'simulated receipt write loss'); END")
                        if contention:
                            # Only the temporary engine directory is locked. Never
                            # acquire the machine's account lock on behalf of a user.
                            lease=storage/'model/engine.lease'
                            assert not lease.is_symlink() and lease.is_file()
                            held=lease.open('r+b')
                            fcntl.flock(held,fcntl.LOCK_EX|fcntl.LOCK_NB)
                        print('armed',flush=True)
                    if event['state']=='gpu_assignment_declined':
                        assert contention and held and event['outcome']=='resource_rejected'
                        assert not event['cleanup_confirmed']
                        held.close()
                        held=None
                        # Assert the same process stays available for heartbeats
                        # but receives no new manual permission.
                        assert not select.select([sys.stdin],[],[],7)[0] and proc.poll() is None
                        completed=True
                        break
                    if event['state'] in ('execution_stopped','cloud_cleanup_confirmed','output_unconfirmed','response_committed','gpu_cleanup_recovered'):
                        print(event['state'],event.get('outcome'),event.get('cleanup_confirmed'),file=sys.stderr,flush=True)
                    if event['state']=='gpu_cleanup_recovered':recovered=True
                    if event['state']=='cloud_cleanup_confirmed':
                        assert not contention
                        completed=True
                        break
            finally:
                if held:held.close()
                if proc.poll() is None:proc.send_signal(signal.SIGINT)
                proc.wait(timeout=70)
            if inject:
                assert proc.returncode!=0 and not completed
            else:
                assert proc.returncode==0 and completed and recovered==restarting
            if args['waiter']:
                assert waiting is True, "No confirmed second Worker wait during the active grant"
                print("PERSONAL_GPU_WAITER active_grant=1 other_commands=0 other_grants=0 graceful_stop=1",file=sys.stderr,flush=True)

    attempt(inject=args['recovery'])
    if contention:
        with sqlite3.connect(journal.as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute('SELECT state FROM execution_commands').fetchall()==[('rejected',)]
            assert db.execute('SELECT receipt IS NOT NULL FROM execution_rejections').fetchall()==[(1,)]
            for table in ['cpu_runs','gpu_residency','cpu_cleanup_facts','execution_outputs']:
                assert db.execute('SELECT count(*) FROM '+table).fetchone()==(0,)
        with sqlite3.connect((storage/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute('SELECT count(*) FROM grants').fetchone()==(0,)
            assert db.execute('SELECT state FROM slots').fetchall()==[('idle',)]
        assert not (storage/'model/process.json').exists() and observe()==initial
        print('released',flush=True)
        return
    if args['recovery']:
        # The fixture trigger aborted the transaction, not the real device.
        # No receipt, process state or lock is fabricated or manually cleared.
        assert marker.stat().st_size>0
        with sqlite3.connect(journal) as db:
            assert db.execute('SELECT count(*) FROM gpu_residency').fetchone()==(1,)
            assert db.execute('SELECT count(*) FROM cpu_cleanup_facts').fetchone()==(0,)
            assert db.execute('SELECT cleanup_confirmed FROM cpu_runs').fetchall()==[(0,)]
            db.execute('DROP TRIGGER fixture_fail_receipt')
        with sqlite3.connect((storage/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as db:
            assert db.execute('SELECT state FROM grants').fetchall()==[('released',)]
        attempt(restarting=True)
    with sqlite3.connect(journal.as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT count(*) FROM gpu_residency').fetchone()==(0,)
        assert db.execute('SELECT receipt IS NOT NULL FROM cpu_cleanup_facts').fetchall()==[(1,)]
        if args['recovery']:
            assert db.execute('SELECT phase,response_digest,cleanup_confirmed FROM cpu_runs').fetchall()==[('authority_lost',None,1)]
            assert db.execute('SELECT count(*) FROM execution_outputs').fetchone()==(0,)
    if args['handoff']:
        print('worker-finished',flush=True)
        assert select.select([sys.stdin],[],[],180)[0]
        assert sys.stdin.buffer.readline(32)==b'owner-finished\n'
    assert observe()==initial
    record=json.loads((storage/'model/process.json').read_bytes())
    assert record['phase']=='stopped' and not record['cpu_only'] and record['model_sha256']==args['model']
    print('released',flush=True)

work=Path(tempfile.mkdtemp(prefix='orange-personal-gpu-',dir='/tmp'))
try:
    run(work)
finally:
    # Never delete another program's lock or overwrite a pending marker.
    import shutil
    for leaf in ('client-aa.key','client-aa.pem','ca.pem'):(work/leaf).unlink(missing_ok=True)
    if marker.exists() and marker.stat().st_size:
        print('GPU needs recovery. Retained test worker at',work,file=sys.stderr)
    else:
        shutil.rmtree(work)
"""

def main():
    assert __debug__
    local_port,node,profile_id=sys.argv[1:]
    handoff=os.environ.get('ORANGE_TEST_GPU_HANDOFF')
    if handoff:
        handoff=Path(handoff)
        assert handoff.resolve()==handoff and handoff.parent==Path('/private/tmp')
        assert handoff.name.startswith('oa-handoff-') and handoff.is_dir()
        assert handoff.stat().st_uid==os.getuid() and not handoff.stat().st_mode&0o077
        assert not (handoff/'worker-active').exists() and not (handoff/'owner-finished').exists()
    def wait_for(name,seconds):
        until=time.monotonic()+seconds
        while not (handoff/name).is_file():
            if time.monotonic()>=until:raise TimeoutError('Missing handoff barrier '+name)
            time.sleep(.04)
    assert 1024<=int(local_port)<=65535
    host=os.environ['ORANGE_TEST_GPU_HOST']
    assert re.fullmatch(r'[a-z_][a-z0-9_-]*@[0-9.]+',host)
    addr=ipaddress.IPv4Address(host.split('@')[1])
    assert any(addr in ipaddress.ip_network(c) for c in ('10.0.0.0/8','172.16.0.0/12','192.168.0.0/16'))
    control=Path(os.environ['ORANGE_TEST_GPU_SOCKET'])
    assert control.is_socket() and control.stat().st_uid==os.getuid()
    worker=Path(os.environ['ORANGE_TEST_GPU_BINARY'])
    assert worker.name=='orange-worker' and worker.stat().st_size<268435456
    binary=worker.read_bytes()
    digest=hashlib.sha256(binary).hexdigest()
    assert digest==os.environ['ORANGE_TEST_GPU_DIGEST'] and binary.startswith(b'\x7fELF')
    root=Path(os.environ['ORANGE_WORKER_TLS_DIR'])
    assert root.name.startswith('orange-worker-mtls-') and root.stat().st_uid==os.getuid()
    assert not root.stat().st_mode&0o077
    ssh=['ssh','-F','/dev/null','-T','-o','ForwardAgent=no','-o','BatchMode=yes',
         '-o','StrictHostKeyChecking=yes','-S',str(control)]
    subprocess.run([*ssh,'-O','check',host],check=True,timeout=6)
    forward=['-R',f'127.0.0.1:{local_port}:127.0.0.1:{local_port}',host]
    subprocess.run([*ssh,'-O','forward',*forward],check=True,timeout=10)
    try:
        args=dict(node=node,handoff=bool(handoff),waiter=os.getenv('ORANGE_TEST_GPU_WAITER')=='1',contention=os.getenv('ORANGE_TEST_GPU_CONTENTION')=='1',recovery=os.getenv('ORANGE_TEST_GPU_RECOVERY')=='1',profile_id=profile_id,size=len(binary),digest=digest,port=int(local_port),
                  model='74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db')
        for leaf in ['ca.pem','client-aa.pem','client-aa.key']:
            assert (root/leaf).is_file() and not (root/leaf).is_symlink()
            args[leaf]=(root/leaf).read_text()
        script=REMOTE.encode()
        launcher=shlex.join(['python3','-IBu','-c',LOADER,str(len(script)),hashlib.sha256(script).hexdigest()])
        with subprocess.Popen([*ssh,host,launcher],
                              stdin=subprocess.PIPE,stdout=subprocess.PIPE) as remote:
            try:
                remote.stdin.write(script)
                remote.stdin.flush()
                assert remote.stdout.readline(64)==b'ready\n'
                remote.stdin.write(json.dumps(args).encode()+b'\n')
                remote.stdin.write(binary)
                remote.stdin.flush()
                report=json.loads(remote.stdout.readline(8192))
                print(json.dumps(report),flush=True)
                assert sys.stdin.readline(20)=='run\n'
                if handoff:wait_for('owner-ready',180)
                remote.stdin.write(b'run\n')
                remote.stdin.flush()
                import select
                assert select.select([remote.stdout],[],[],40)[0] and remote.stdout.readline(64)==b'armed\n'
                print('armed',flush=True)
                if handoff:
                    assert select.select([remote.stdout],[],[],45)[0] and remote.stdout.readline(64)==b'worker-active\n'
                    (handoff/'worker-active').touch(mode=0o600,exist_ok=False)
                    assert select.select([remote.stdout],[],[],160)[0] and remote.stdout.readline(64)==b'worker-finished\n'
                    wait_for('owner-finished',170)
                    remote.stdin.write(b'owner-finished\n')
                    remote.stdin.flush()
                readable=select.select([sys.stdin,remote.stdout],[],[],180)[0]
                if remote.stdout not in readable:raise RuntimeError('Lost test owner or deadline')
                assert remote.stdout.readline(64)==b'released\n'
            finally:
                remote.stdin.close()
                remote.wait(timeout=80)
            assert remote.returncode==0
    finally:
        subprocess.run([*ssh,'-O','cancel',*forward],check=True,timeout=10)
if __name__=='__main__':
    if not __debug__:raise RuntimeError("Assertions required")
    main()
