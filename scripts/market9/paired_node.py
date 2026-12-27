"""Private SSH stdin driver for the single-use desktop-to-friend test."""
import json
import os
from pathlib import Path
import re
import runpy
import select
import signal
import subprocess as sp
import sys
import tempfile
import time
import uuid
import hashlib

MODEL = '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d'
VERSION = 'qwen35-9b-q4km-text-v1'


def expect_command(name, timeout=95):
    if not select.select([sys.stdin], [], [], timeout)[0]:
        raise TimeoutError('No test-controller command')
    if sys.stdin.buffer.readline(64).strip() != name.encode():
        raise RuntimeError('Test-controller connection closed')


def receive(folder):
    files = json.loads(sys.stdin.buffer.readline(4096))
    assert set(files) == {'orange-worker', 'orange-user-api', 'meter_receipt', 'ubuntu.py', 'worker.py'}
    for name, (digest, size) in files.items():
        assert 0 < size <= (48000 if name.endswith('.py') else 160*1024*1024)
        path = folder / name
        with path.open('xb') as f:
            while size:
                block = sys.stdin.buffer.read(min(size, 1024*1024))
                assert block
                f.write(block)
                size -= len(block)
        with path.open('rb') as f:
            assert hashlib.file_digest(f, 'sha256').hexdigest() == digest
        if not name.endswith('.py'):
            path.chmod(0o700)
    return runpy.run_path(str(folder/'ubuntu.py'))


def ports(server, log):
    until = time.monotonic()+120
    while server.poll() is None and time.monotonic()<until:
        text = log.read_text(errors='replace')
        api = re.search(r'Development User API listening on 127\.0\.0\.1:(\d+);', text)
        gateway = re.search(r'Development output Gateway listening on 127\.0\.0\.1:(\d+)', text)
        if api and gateway:
            return int(api[1]),int(gateway[1])
        time.sleep(.15)
    raise RuntimeError('Temporary API failed to become ready')


def provision(r, config, support):
    # Only the database created by this run is accepted. The independent
    # refund reviewer and bootstrap account are never sent to this machine.
    assert re.fullmatch(r'postgresql://oa_buyer:[a-f0-9]{48}@127\.0\.0\.1:\d{4,5}/orange_trial_[0-9a-f]{32}',config['db'])
    assert re.fullmatch(r'http://127\.0\.0\.1:\d{4,5}',config['issuer'])
    for k in ('node','profile'):
        assert str(uuid.UUID(config[k], version=4))==config[k]
    sha=support['sha']
    model=support['WEIGHTS']
    assert model.stat().st_size==5629109120 and sha(model)==MODEL
    manifest=model.parent.parent/'manifests/registry.ollama.ai/library/qwen3.5/9b'
    assert sha(manifest)=='85879493124988ce76ff36a6ac583504cc8d893727db6a0c4f9992a079e6ca49'
    assert sha(model.parent/'sha256-50cbab8a892c5f2993b8c7351a99182507472def3b1374558308605d99b86b32')=='50cbab8a892c5f2993b8c7351a99182507472def3b1374558308605d99b86b32'
    assert sha(Path('/usr/local/lib/ollama/llama-server'))=='234b05b2138264f8fb263c3205e85f4c290e8afe5067e280a4f6f90cdac5696b'
    support['certificates'](r)
    for sub in ['meter-state','objects']:
        (r/sub).mkdir(mode=0o700)
    meter = r/'meter'
    meter.write_bytes(support['METER'])
    meter.chmod(0o700)
    (r/'meter.json').write_text(json.dumps(dict(protocol=1, runtime_directory=str(r/'meter-state'),
        executable=str(meter),executable_sha256=sha(meter),model=str(model),model_sha256=MODEL,
        model_version=VERSION,model_bytes=model.stat().st_size,context_tokens=4096)))
    (r/'gateway.json').write_text(json.dumps(dict(gateway_instance_id=str(uuid.uuid4()),
        server_certificate_file=str(r/'server.pem'),server_key_file=str(r/'server.key'),client_ca_file=str(r/'ca.pem'))))
    (r/'identity.json').write_text(json.dumps(dict(issuer=config['issuer'],environment='dev',
        client_id='orange-user',client_secret=os.urandom(32).hex(),required_acr='1',user_origin='https://127.0.0.1:43122')))
    clean=dict(HOME=str(r),PATH='/usr/bin:/bin',TMPDIR=str(r))
    # Ask a second, independent supervised CPU meter to describe the profile
    # rather than building a metering descriptor from an untrusted GPU claim.
    result=sp.run([r/'meter_receipt'],cwd=r,capture_output=True,env=clean,timeout=140)
    if result.returncode:
        detail = result.stderr.decode(errors='replace')
        cause = next((term for term in ('NotFound','PermissionDenied','Invalid','Unavailable',
                     'private (0700)','private 0600','Integrity','Busy') if term in detail), 'unknown')
        raise RuntimeError('Trusted counter probe refused: '+cause)
    receipt=json.loads(result.stdout)
    assert receipt['model_version']==VERSION and receipt['model_sha256']==MODEL
    assert receipt['executable_sha256']==sha(meter)
    assert json.loads((r/'meter-state/process.json').read_bytes())['phase']=='stopped'
    env=dict(clean,ORANGE_ENV='development',DATABASE_URL=config['db'],
        ORANGE_USER_CONFIG_FILE=str(r/'identity.json'),ORANGE_USER_BIND='127.0.0.1:0',
        ORANGE_METER_CONFIG=str(r/'meter.json'),ORANGE_ARTIFACT_ROOT=str(r/'objects'),
        ORANGE_WORKER_GATEWAY_CONFIG=str(r/'gateway.json'),ORANGE_WORKER_GATEWAY_BIND='127.0.0.1:0')
    return receipt,env


def stop(child):
    if child.poll() is None:
        child.send_signal(signal.SIGINT)
        try:
            child.wait(timeout=60)
        except sp.TimeoutExpired:
            os.killpg(child.pid,signal.SIGKILL)
            child.wait(timeout=8)
            raise


def trial(r, support):
    check = support['check_idle']
    original = check()
    assert int(re.search(r'MemAvailable:\s+(\d+)',Path('/proc/meminfo').read_text())[1]) >= 12*1024**2
    print('idle',flush=True)
    config=json.loads(sys.stdin.buffer.readline(4096))
    meter,env=provision(r,config,support)
    assert check()==original
    server_log=r/'server.log'
    with server_log.open('wb') as output, sp.Popen([r/'orange-user-api'], cwd=r, env=env,
            stdin=sp.DEVNULL,stdout=output,stderr=sp.STDOUT,start_new_session=True) as server:
        try:
            api,gateway=ports(server,server_log)
            assert 1024<=api<=65535 and 1024<=gateway<=65535 and api!=gateway
            worker_cmd=[sys.executable,'-IBu',r/'worker.py',str(gateway),config['node'],config['profile']]
            with sp.Popen(worker_cmd,stdin=sp.PIPE,stdout=sp.PIPE,stderr=output,bufsize=0,cwd=r,
                    env=dict(HOME=str(Path.home()),PATH='/usr/bin:/bin'),start_new_session=True) as worker:
                try:
                    assert select.select([worker.stdout],[],[],65)[0]
                    gpu=json.loads(worker.stdout.readline(8192))
                    print(json.dumps(dict(api=api,meter=meter,review=gpu,leaf=support['sha'](r/'client-aa.der'))),flush=True)
                    expect_command('allow-one',225)
                    assert check()==original
                    worker.stdin.write(b'run\n')
                    assert select.select([worker.stdout],[],[],40)[0] and worker.stdout.readline(80)==b'armed\n'
                    print('armed',flush=True)
                    assert select.select([worker.stdout,sys.stdin],[],[],175)[0]==[worker.stdout]
                    assert worker.stdout.readline(80)==b'released\n'
                    assert worker.wait(timeout=20)==0 and (r/'worker-released').is_file()
                finally:
                    worker.stdin.close()
                    if worker.poll() is None:
                        try:
                            worker.wait(timeout=80)
                        except sp.TimeoutExpired:
                            stop(worker)
                            raise
            assert check()==original
            print('released',flush=True)
            expect_command('close',140)
        finally:
            stop(server)
        assert server.returncode==0
    state=json.loads((r/'meter-state/process.json').read_bytes())
    assert state['cpu_only'] and state['phase']=='stopped' and state['model_sha256']==MODEL
    assert check()==original


def main():
    assert __debug__ and os.getuid()!=0 and sys.platform=='linux'
    os.umask(0o077)
    print('ready',flush=True)
    with tempfile.TemporaryDirectory(prefix='oa-paired-',dir='/tmp') as folder:
        r=Path(folder)
        support=receive(r)
        trial(r,support)
    assert not r.exists()
    print('clean',flush=True)


if __name__=='__main__':
    main()
