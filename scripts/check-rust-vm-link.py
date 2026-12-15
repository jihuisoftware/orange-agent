"""Mac -> loopback-only personal Linux node. Requires an existing owner SSH connection."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import selectors
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

HERE=Path(__file__).resolve().parent


def agent(pin,cargo=False):
    # stdout is a private channel to the test parent. Never log pairing data.
    if sys.stdout.isatty():raise RuntimeError('private pipe required')
    signal.alarm(180)
    harness=runpy.run_path(str(HERE/'check-scheduled-node.py'))
    cfg=json.loads((Path.home()/'.local/share/orange-personal/config.json').read_bytes())
    cfg.update(bind='127.0.0.1:0',allow_private_lan=False)
    with tempfile.TemporaryDirectory(prefix='oa-vm-link-') as tmp:
        state=Path(tmp)
        opts={'cargo':(Path('cargo-vm').resolve(),pin)} if cargo else {'vm':(Path('vm').resolve(),pin)}
        with harness['running'](Path('node').resolve(),state,cfg,workspaces=True,**opts) as (offer,_):
            print(json.dumps(offer),flush=True)
            with sqlite3.connect((state/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                for cmd in sys.stdin:
                    if cmd.strip()=='offline':
                        def status():
                            return db.execute('SELECT state,sha FROM workspaces').fetchone()
                        assert status()==('queued',None)
                        seen_running=False
                        for _ in range(360):
                            phase,sha=status()
                            if phase=='completed':break
                            assert phase in ('queued','running'),phase
                            seen_running |= phase=='running'
                            time.sleep(.2)
                        assert phase=='completed' and seen_running and sha
                        print(json.dumps(dict(sha=sha)),flush=True)
                    elif cmd.strip()=='verify':
                        assert db.execute('SELECT state,lease,manifest,output FROM workspaces').fetchall()==[('deleted',None,None,None)]
                        assert db.execute('SELECT count(*) FROM workspace_parts').fetchone()==(0,)
                        assert db.execute('SELECT revoked FROM peers').fetchall()==[(1,)]
                        print('purged',flush=True)
                        return
                    else:raise ValueError('unknown check')


def check(args,base):
    assert re.fullmatch(r'[a-zA-Z0-9_][a-zA-Z0-9_.@-]+',args.host)
    assert re.fullmatch(r'/var/tmp/oa-project\.[A-Za-z0-9]+(?:/kit)?',args.folder)
    ssh=['ssh','-S',str(args.socket),'-o','BatchMode=yes','-o','StrictHostKeyChecking=yes','-o','ConnectTimeout=8']
    process=subprocess.Popen([*ssh,args.host,'cd '+args.folder+' && exec python3 -I scripts/check-rust-vm-link.py --agent --pin '+args.pin],
                           stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
    def reply(timeout):
        with selectors.DefaultSelector() as sel:
            sel.register(process.stdout,selectors.EVENT_READ)
            assert sel.select(timeout),'timed out waiting for private test'
        line=process.stdout.readline()
        assert line,'remote test stopped'
        return line.strip()
    def send(value):
        process.stdin.write(value+'\n')
        process.stdin.flush()
    try:
        offer=json.loads(reply(45))
        addr=urlsplit(offer['endpoint'])
        assert addr.hostname=='127.0.0.1' and addr.scheme=='https'
        local=base/'offer.json'
        local.write_text(json.dumps(offer))
        route=f'127.0.0.1:{addr.port}:127.0.0.1:{addr.port}'
        @contextlib.contextmanager
        def link():
            def mode(op):
                subprocess.run([*ssh,'-O',op,'-L',route,args.host],check=True,timeout=15)
            mode('forward')
            try:yield
            finally:mode('cancel')
        root=base/'domain'
        shutil.copytree(HERE.parent/'crates/domain/src',root/'src')
        client=base/'client'
        def cli(*ops,fail=False):
            r=subprocess.run([sys.executable,'-I',HERE.parent/'distribution/personal/workspace.py',client,*ops],capture_output=True,timeout=20)
            if fail:
                assert r.returncode!=0
                return
            assert r.returncode==0,(ops[0],r.stderr[-160:])
            return json.loads(r.stdout)
        review=cli('prepare','--offer',local,'--device',offer['device'],'--endpoint',offer['endpoint'],
                   '--source',root,'--rust-vm',args.pin,'--delay','15','src/identity.rs','src/price_units.rs')
        with link():
            assert cli('upload','--approve',review['upload'],'--limit','1')['received']==[0]
        with link():
            ready=cli('upload','--approve',review['upload'])
            assert ready['uploaded']==2 and ready['received']==[0,1,2]
            assert cli('execute','--approve',ready['execute'])['state']=='queued'
        send('offline')
        receipt=json.loads(reply(90))
        with link():
            part=root/'src/identity.rs'
            original=part.read_bytes()
            part.write_bytes(original+b'\n')
            cli('result',fail=True)
            part.write_bytes(original)
            result=cli('result')
            assert result['state']=='completed' and receipt['sha']==result['sha256']
            data=json.loads(result['result'])
            assert result['tests_passed'] and '7 passed; 0 failed' in data['log'],data['log'][-300:]
            cli('export','--sha256',result['sha256'])
            assert hashlib.sha256((client/'result.txt').read_bytes()).hexdigest()==receipt['sha']
            cli('delete')
            cli('revoke')
        send('verify')
        assert reply(20)=='purged'
        assert process.wait(35)==0
        print(json.dumps(dict(guest='KVM',vm=args.pin,project='crates/domain',files=review['workspace']['files']+[review['workspace']['module']],
                     tests=7,resumed=True,client_disconnected=True,ssh_control_remained=True,stale_result_denied=True,
                     result_sha256=receipt['sha'],deleted=True,revoked=True)))
    finally:
        process.stdin.close()
        if process.poll() is None:process.wait(40)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--pin',required=True)
    parser.add_argument('--agent',action='store_true')
    parser.add_argument('--cargo',action='store_true')
    parser.add_argument('--host')
    parser.add_argument('--socket',type=Path)
    parser.add_argument('--folder')
    args=parser.parse_args()
    assert re.fullmatch('[0-9a-f]{64}',args.pin)
    if args.agent:agent(args.pin,args.cargo)
    else:
        with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-vm-client-') as d:
            check(args,Path(d))
