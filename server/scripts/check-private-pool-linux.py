#!/usr/bin/env python3.12
"""Use an authorized SSH control connection and an ephemeral, loopback-only Linux pool node.
The installed service and its pairing/lease databases are never changed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import selectors
import shlex
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

ROOT=Path(__file__).resolve().parents[1]
REMOTE=r"""
import hashlib,json,os,select,signal,sqlite3,subprocess,sys,tempfile,time
from pathlib import Path
os.umask(0o077)
if os.getuid()==0 or sys.platform!='linux' or not __debug__:raise RuntimeError('personal Linux account required')
root=Path.home()/'.local/share/orange-personal'
def digest(path):
    if not path.is_file() or path.is_symlink(): raise RuntimeError('expected regular file')
    with path.open('rb') as f: return hashlib.file_digest(f,'sha256').hexdigest()
length=int(sys.argv[1])
assert 0<length<=67108864
pins,backend=json.loads(sys.argv[2])
with tempfile.TemporaryDirectory(prefix='oa-v4-',dir='/tmp') as work:
    work=Path(work)
    node=work/'node'
    with node.open('xb') as f:
        while length:
            chunk=sys.stdin.buffer.read(min(length,1024*1024))
            if not chunk:raise RuntimeError('incomplete test node')
            f.write(chunk)
            length-=len(chunk)
    assert digest(node)==pins['node']
    node.chmod(0o700)
    for path,expected in backend.items():
        assert digest(Path(path))==expected
    for filename,expected in pins.items():
        if filename!='node':assert digest(root/filename)==expected
    cfg=json.loads((root/'config.json').read_bytes())
    assert cfg['model']==str(root/'qwen2.5-0.5b-instruct-q4_k_m.gguf')
    assert cfg['executable']==str(root/'run-llama12') and cfg['executable_sha256']==pins['run-llama12']
    assert cfg['nvidia']['min_free_mib']>=2048
    before=subprocess.check_output(['systemctl','--user','show','-p','MainPID','--value','orange-personal.service'],timeout=8)
    assert int(before)>0
    def active():
        return set(subprocess.check_output(['/usr/bin/nvidia-smi','--query-compute-apps=pid',
            '--format=csv,noheader'],text=True,timeout=12).split())
    if active():raise RuntimeError('GPU in use')
    cfg['bind']='127.0.0.1:0'
    cfg['allow_private_lan']=False
    config=work/'config.json'
    config.write_text(json.dumps(cfg))
    state=work/'state'
    state.mkdir(mode=0o700)
    with subprocess.Popen([node,config,state,'--pool','--pair'],cwd=work,stdout=subprocess.PIPE,stdin=subprocess.DEVNULL) as p:
        try:
            assert select.select([p.stdout],[],[],30)[0]
            greeting=json.loads(p.stdout.readline())
            offer=json.loads((state/'pair.json').read_bytes())
            assert greeting['device']==offer['device'] and greeting['endpoint']==offer['endpoint']
            print(json.dumps(offer),flush=True)
            record=state/'engine/process.json'
            observed=set()
            end=time.monotonic()+540
            while not select.select([sys.stdin.buffer],[],[],.08)[0]:
                if p.poll() is not None or time.monotonic()>=end:raise TimeoutError('controller or node stopped')
                if observed:continue
                try:engine=json.loads(record.read_bytes())
                except FileNotFoundError:continue
                pid=str(engine.get('pid'))
                if pid.isdigit() and engine['phase'] in ('starting','ready'):
                    assert engine['cpu_only'] is False and engine['model_sha256']==pins[Path(cfg['model']).name]
                    if pid in active():observed.add(pid)
            done=sys.stdin.buffer.readline()
        finally:
            if p.poll() is None:p.send_signal(signal.SIGINT)
            try:assert p.wait(45)==0
            except subprocess.TimeoutExpired:
                p.kill()
                p.wait()
                raise
    if done!=b'complete\n':raise RuntimeError('test terminated early')
    with sqlite3.connect((state/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT count(*),count(answer),min(state) FROM tasks').fetchone()==(1,0,'deleted')
        assert db.execute('SELECT count(*) FROM peers WHERE revoked=0').fetchone()==(0,)
    assert observed and not active()
    assert json.loads(record.read_bytes())['phase']=='stopped'
    with sqlite3.connect((state/'broker.sqlite').as_uri()+'?mode=ro',uri=True) as broker:
        assert broker.execute('SELECT state,mode FROM grants').fetchall()==[('released','local')]
        assert broker.execute('SELECT state FROM slots').fetchall()==[('idle',)]
    assert before==subprocess.check_output(['systemctl','--user','show','-p','MainPID','--value','orange-personal.service'],timeout=8)
assert not work.exists()
print('POOL_GPU observed=true released=1 slotsIdle=1 stopped=true',flush=True)
print('POOL_LINUX activeServiceUnchanged=true tasks=1 retainedAnswers=0 revoked=true noComputeProcess=true tempRemoved=true',flush=True)
"""


def main():
    if not __debug__:raise RuntimeError('assertions required')
    parser=argparse.ArgumentParser()
    for key in ('socket','linux-node','local-node','desktop','bridge','runtime'):
        parser.add_argument('--'+key,type=Path,required=True)
    parser.add_argument('--target',required=True)
    parser.add_argument('--extension',action='store_true',help='Route a selected local MCP excerpt through the pool')
    args=parser.parse_args()
    if args.target.startswith('-') or not args.socket.is_socket() or args.socket.stat().st_uid!=os.getuid():
        raise ValueError('Expected an existing SSH control connection')
    os.umask(0o077)
    settings=runpy.run_path(str(ROOT/'distribution/personal/linux-node.py'))
    pins=settings['PINS']
    binary=args.linux_node.read_bytes()
    if hashlib.sha256(binary).hexdigest()!=pins['node']:raise ValueError('unreviewed test node')
    ssh=['ssh','-F','/dev/null','-o','StrictHostKeyChecking=yes','-o','BatchMode=yes','-S',str(args.socket)]
    subprocess.run([*ssh,'-O','check',args.target],check=True,timeout=8)
    command=shlex.join(['python3','-I','-u','-c',REMOTE,str(len(binary)),json.dumps([pins,settings['BACKEND']])])
    with tempfile.TemporaryDirectory(prefix='oa-remote-',dir='/private/tmp') as temp, subprocess.Popen(
        [*ssh,'-T',args.target,command],stdin=subprocess.PIPE,stdout=subprocess.PIPE) as p:
        ready=False
        try:
            p.stdin.write(binary)
            p.stdin.flush()
            with selectors.DefaultSelector() as sel:
                sel.register(p.stdout,selectors.EVENT_READ)
                if not sel.select(60):raise TimeoutError('temporary node did not start')
            offer=json.loads(p.stdout.readline())
            url=urlsplit(offer['endpoint'])
            assert url.hostname=='127.0.0.1' and url.scheme=='https' and url.port>=1024
            file=Path(temp)/'pair.json'
            file.write_text(json.dumps(offer))
            spec=f'127.0.0.1:{url.port}:127.0.0.1:{url.port}'
            subprocess.run([*ssh,'-O','forward','-L',spec,args.target],timeout=12,check=True)
            try:
                subprocess.run([sys.executable,'-B',args.desktop/'scripts/check-owned-pool.py',
                    '--node',args.local_node,'--runtime',args.runtime,'--bridge',args.bridge,'--pair',file,
                    '--device',offer['device'],'--endpoint',offer['endpoint'],
                    *(['--extension'] if args.extension else [])],timeout=475,check=True)
                ready=True
            finally:
                subprocess.run([*ssh,'-O','cancel','-L',spec,args.target],timeout=12,check=True)
        finally:
            if ready:p.stdin.write(b'complete\n')
            p.stdin.close()
            status=p.wait(timeout=65)
        gpu=p.stdout.readline().decode().strip()
        result=p.stdout.readline().decode().strip()
        assert gpu=='POOL_GPU observed=true released=1 slotsIdle=1 stopped=true'
        assert status==0 and result.startswith('POOL_LINUX ')
        print(gpu)
        print(result)


if __name__=='__main__':
    main()
