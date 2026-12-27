"""Scratch-only Linux side of the single 9B sandbox purchase. Runs inside SSH."""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import signal
import subprocess as sp
import sys
import tempfile
import time

MODEL = '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d'
SIZE = 5629109120
ROOT = Path.home()/'.local/share/orange-personal'
WEIGHTS = Path('/var/snap/ollama/common/models/blobs/sha256-'+MODEL)
BACKEND = ROOT/'run-llama12'
CAPACITY = 10500
MARKER = Path('/run/user') / str(os.getuid()) / 'orange-question.lock'
TEST = 'input_cases::cpu_cases::pricing_cases::personal_order::gpu::one_gpu_order'
# Both processes use the model runtime's pinned non-thinking template.
METER = b"""#!/bin/sh
export CUDA_VISIBLE_DEVICES=''
export LD_LIBRARY_PATH=/usr/local/lib/ollama/cuda_v12:/usr/local/lib/ollama
exec /usr/local/lib/ollama/llama-server "$@"
"""


def sha(p):
    assert p.is_file() and not p.is_symlink()
    with p.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def check_idle():
    status = json.loads(sp.check_output([ROOT/'node','--control',ROOT/'state','status'],timeout=8))
    assert not status.get('active') and not status['paused'] and not status['quarantined']
    assert not MARKER.exists() or MARKER.stat().st_size == 0
    assert not sp.check_output(['nvidia-smi','--query-compute-apps=pid','--format=csv,noheader,nounits'],timeout=7).strip()
    free = sp.check_output(['nvidia-smi','--query-gpu=memory.free','--format=csv,noheader,nounits'],timeout=7)
    assert int(free.strip()) >= CAPACITY
    return status['device'], status['peers']


def receive_bundle(folder):
    header = json.loads(sys.stdin.buffer.readline(4096))
    assert set(header) == {'orange-worker', 'worker_sessions', 'trial.py', 'personal_gpu_trial.py'}
    for name, (expected, size) in header.items():
        assert 0 < size <= (160*1024*1024 if not name.endswith('.py') else 48000)
        path = folder/name
        with path.open('xb') as f:
            left = size
            while left:
                block = sys.stdin.buffer.read(min(1024*1024, left))
                assert block
                f.write(block)
                left -= len(block)
        assert sha(path) == expected
        path.chmod(0o700 if not name.endswith('.py') else 0o600)
    out = sp.check_output([folder/'worker_sessions','--list','--exact',TEST],cwd=folder,timeout=8)
    assert (TEST+': test').encode() in out and b'1 test, 0 benchmarks' in out


def certificates(path):
    def run(*args):
        sp.run(['/usr/bin/openssl', *args],check=True,cwd=path,stdout=sp.DEVNULL,stderr=sp.PIPE,timeout=12)
    run('req','-x509','-newkey','ec','-pkeyopt','ec_paramgen_curve:P-256','-nodes','-batch',
        '-days','1','-subj','/CN=Orange-Test-CA','-keyout','ca.key','-out','ca.pem',
        '-addext','basicConstraints=critical,CA:TRUE','-addext','keyUsage=critical,keyCertSign,cRLSign')
    for name, use in [('server','serverAuth'), ('client-aa','clientAuth')]:
        run('req','-new','-newkey','ec','-pkeyopt','ec_paramgen_curve:P-256','-nodes','-batch',
            '-subj','/CN=orange-'+name,'-keyout',name+'.key','-out',name+'.csr')
        ext = 'basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nextendedKeyUsage='+use
        if name == 'server':
            ext += '\nsubjectAltName=DNS:localhost,IP:127.0.0.1'
        (path/'leaf.ext').write_text(ext+'\n')
        run('x509','-req','-in',name+'.csr','-CA','ca.pem','-CAkey','ca.key','-set_serial',
            str(int.from_bytes(os.urandom(16),'big') or 1),'-days','1','-out',name+'.pem','-extfile','leaf.ext')
        run('x509','-in',name+'.pem','-outform','DER','-out',name+'.der')
    (path/'ca.key').unlink()


def ask(op, data):
    print(json.dumps(dict(op=op, ids=data)),flush=True)
    answer = json.loads(sys.stdin.buffer.readline(8192))
    assert answer['op']==op and isinstance(answer['result'],dict)
    return answer['result']


def exercise(folder, env):
    # The fixture has two fixed operations only. No remote shell or
    # database management service is installed or exposed.
    cmd=[folder/'worker_sessions',TEST,'--exact','--nocapture','--test-threads=1']
    out=folder/'result'
    with out.open('wb') as output, sp.Popen(cmd,env=env,cwd=folder,start_new_session=True,
            stdin=sp.DEVNULL,stdout=output,stderr=sp.STDOUT) as child:
        try:
            end = time.monotonic()+310
            ops=['start','list-node']
            while child.poll() is None and time.monotonic()<end:
                if select.select([sys.stdin],[],[],0.12)[0]:
                    raise RuntimeError('Controller disconnected')
                if not ops:continue
                name=ops[0]
                path=folder/(name+'.request')
                if path.is_file():
                    data=json.loads(path.read_text())
                    reply=ask(name,data)
                    stage=folder/'answer.tmp'
                    stage.write_text(json.dumps(reply))
                    stage.rename(folder/(name+'.result'))
                    ops.pop(0)
            if child.poll() is None:
                raise TimeoutError('Test timeout')
        finally:
            # This group contains only processes created for this fixture.
            try:
                os.killpg(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            child.wait(timeout=20)
    log=out.read_text(errors='replace')
    if child.returncode != 0 or ops:
        # Keep diagnostics free of credentials, user paths and model text.
        where=re.findall(r'panicked at (?:.*?/)?([a-z0-9_]+\.rs:\d+:\d+)', log)
        codes=sorted(set(re.findall(r'\b(?:[0-9]{2}[0-9A-Z]{3}|[A-Z_]{4,60})\b',log)))
        errors=[s for s in ['Meter','Launch','model','timeout','refused','permission denied','invalid','expected',
            'connection','not found','No such file','credentials','Unavailable','Integrity','catalog','review','failed assertion',
            'ordinary','budget','admission','GPU','No eligible','unknown','capacity','cleanup'] if s.lower() in log.lower()]
        print(json.dumps(dict(op='failed',where=where,errors=errors,codes=[c for c in codes if c.isalnum() and c[0].isdigit()][:4])),flush=True)
        raise RuntimeError('Market did not pass')
    assert re.search(r'test result: ok\. 1 passed; 0 failed; 0 ignored;',log)
    metrics=[]
    for label in ['USD_MICROS ', 'PERSONAL_GPU ']:
        line,=[s[s.index(label):] for s in log.splitlines() if label in s]
        assert len(line)<1300
        metrics.append(line)
    assert (folder/'worker-released').is_file()
    return metrics


def main():
    assert __debug__ and os.getuid()!=0 and sys.platform=='linux'
    os.umask(0o077)
    before=check_idle()
    assert int(re.search(r'MemAvailable:\s+(\d+)',Path('/proc/meminfo').read_text())[1]) >= 12*1024**2
    assert WEIGHTS.stat().st_size==SIZE and sha(WEIGHTS)==MODEL
    manifest=WEIGHTS.parent.parent/'manifests/registry.ollama.ai/library/qwen3.5/9b'
    assert sha(manifest)=='85879493124988ce76ff36a6ac583504cc8d893727db6a0c4f9992a079e6ca49'
    layers=json.loads(manifest.read_bytes())['layers']
    item,=[v for v in layers if v['mediaType']=='application/vnd.ollama.image.model']
    license,=[v for v in layers if v['mediaType']=='application/vnd.ollama.image.license']
    assert item['digest']=='sha256:'+MODEL and item['size']==SIZE
    assert sha(WEIGHTS.parent/license['digest'].replace(':','-'))=='50cbab8a892c5f2993b8c7351a99182507472def3b1374558308605d99b86b32'
    assert sha(BACKEND)=='cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47'
    assert sha(Path('/usr/local/lib/ollama/llama-server'))=='234b05b2138264f8fb263c3205e85f4c290e8afe5067e280a4f6f90cdac5696b'
    assert sha(Path('/usr/local/lib/ollama/cuda_v12/libggml-cuda.so'))=='245942cf8831559b210fe2c677c9f20c309e383c22dd419cd43dd37b528679a9'
    print('ready',flush=True)
    with tempfile.TemporaryDirectory(prefix='oa-market-',dir='/tmp') as tmp:
        folder=Path(tmp)
        receive_bundle(folder)
        certificates(folder)
        meter=folder/'meter'
        meter.write_bytes(METER)
        meter.chmod(0o700)
        (folder/'profile.json').write_text(json.dumps(dict(model=str(WEIGHTS),model_bytes=SIZE,model_sha256=MODEL,
               executable=str(meter),executable_sha256=sha(meter))))
        assert check_idle()==before
        print('fixture-ready',flush=True)
        config=json.loads(sys.stdin.buffer.readline(4096))
        assert config['trial'].startswith('orange_trial_')
        for role in ('buyer','checker'):
            assert re.fullmatch(r'postgresql://oa_'+role+r':[0-9a-f]{48}@127\.0\.0\.1:[0-9]{4,5}/orange_trial_[0-9a-f]{32}',config[role])
            assert config[role].endswith('/'+config['trial'])
        assert re.fullmatch(r'http://127\.0\.0\.1:\d{4,5}',config['issuer'])
        (folder/'identity.json').write_text(json.dumps(dict(issuer=config['issuer'],environment='dev',client_id='orange-user',
                 client_secret=os.urandom(32).hex(),required_acr='1',user_origin='https://127.0.0.1:43122')))
        env=dict(PATH='/usr/bin:/bin',HOME=str(Path.home()),TMPDIR=tmp,RUST_TEST_THREADS='1',ORANGE_TEST_PYTHON=sys.executable,
            ORANGE_TEST_USER_CONFIG_FILE=str(folder/'identity.json'),ORANGE_REAL_WORKER_PROFILE=str(folder/'profile.json'),
            ORANGE_WORKER_TLS_DIR=tmp,ORANGE_TEST_DATABASE_URL=config['buyer'],ORANGE_VOUCHER_CHECKER_URL=config['checker'],
            ORANGE_TRIAL_DATABASE_FILE='scratch-only',ORANGE_TEST_GPU_VOUCHER='1',ORANGE_PERSONAL_ORDER_TEST='gpu')
        try:
            metrics=exercise(folder,env)
        finally:
            for _ in range(30):
                try:
                    if check_idle()==before:break
                except AssertionError:pass
                time.sleep(.25)
            else:raise RuntimeError('Device release not confirmed')
    assert not folder.exists()
    print(json.dumps(dict(op='done',events=metrics,temporary_removed=True,peers_unchanged=True,device_idle=True)),flush=True)


if __name__=='__main__':
    main()
