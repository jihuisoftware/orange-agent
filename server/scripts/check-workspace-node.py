#!/usr/bin/env python3
"""All probes run a disposable owned node on loopback, no background service."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import sys
import tempfile
import time

BASE=Path(__file__).resolve().parent
S=runpy.run_path(str(BASE/'check-scheduled-node.py'))
CLIENT=BASE.parent/'distribution/personal/workspace.py'


def exercise(root, node, cfg, module):
    state=root/'node'
    state.mkdir()
    folder=root/'input'
    folder.mkdir()
    (folder/'src').mkdir()
    (folder/'readme.txt').write_text('hello\nTODO: verify\n')
    src=folder/'src/notes.txt'
    text='x'*42000+'\nTODO\nTODO'
    src.write_text(text)
    hidden=root/'secret.txt'
    hidden.write_text('not an approved input')
    (folder/'link.txt').symlink_to(hidden)
    beyond=folder/'too-big.txt'
    beyond.write_bytes(b'x'*65537)
    work=root/'client'
    def cli(*args, fail=False, directory=work):
        result=subprocess.run([sys.executable,'-I',CLIENT,directory,*args],input=b'',capture_output=True,timeout=40)
        if fail:
            assert result.returncode!=0, args[0]
            return
        if result.returncode:
            raise AssertionError((args[0],result.stderr.decode()[-400:]))
        return json.loads(result.stdout)
    def prepare(hello, program, files, delay, required, **opts):
        return cli('prepare','--offer',state/'pair.json','--device',hello['device'],
                   '--endpoint',hello['endpoint'],'--source',folder,'--module',program,
                   '--delay',str(delay),'--require',required,*files,**opts)
    def control(action):
        return json.loads(subprocess.check_output([node,'--control',state,action],timeout=10))

    with S['running'](node,state,cfg) as (initial,send):
        assert not control('status')['workspaces']
        send('GET','/v3/workspaces/test',status=404)
    with S['running'](node,state,cfg,workspaces=True) as (hello,send):
        assert control('status')['workspaces'] and initial['device']==hello['device']
        for n,bad in enumerate(['../secret.txt','link.txt','too-big.txt','readme.txt/../secret.txt']):
            prepare(hello,module,[bad],0,'',directory=root/f'bad{n}',fail=True)
        review=prepare(hello,module,['readme.txt','src/notes.txt'],7,'total files=2  lines=5  TODO=3')
        token=review['upload']
        cli('upload','--approve','0'*64,fail=True)
        one=cli('upload','--approve',token,'--limit','2')
        assert one['received']==[0,1] and one['uploaded']==2
        assert control('pause')['paused']
    with S['running'](node,state,cfg,hello,workspaces=True) as (_,send):
        assert control('status')['paused']
        assert cli('result')['received']==[0,1]
        assert not control('resume')['paused']
        src.write_text(text+'changed')
        cli('upload','--approve',token,fail=True)
        src.write_text(text)
        two=cli('upload','--approve',token)
        assert two['uploaded']==1 and two['received']==[0,1,2]
        cli('execute','--approve',token,fail=True)
        assert cli('result')['state']=='uploading'
        control('pair')
        _,other=S['pair'](json.loads((state/'pair.json').read_bytes()),send)
        path='/v3/workspaces/'+one['id']
        send('GET',path,other,status=404)
        send('DELETE',path,other,status=404)
        send('DELETE','/v1/device',other,status=204)
        assert cli('execute','--approve',two['execute'])['state']=='queued'
        cli('execute','--approve',two['execute'],fail=True)
    with S['running'](node,state,cfg,hello,workspaces=True) as (_,send):
        time.sleep(max(0,review['workspace']['start_at']+2-time.time()))
        r=cli('result')
        assert r['state']=='completed',r['state']
        expected='readme.txt  lines=2  TODO=1\nsrc/notes.txt  lines=3  TODO=2\ntotal files=2  lines=5  TODO=3\n'
        assert r['result']==expected and r['sha256']==hashlib.sha256(expected.encode()).hexdigest()
        cli('export','--sha256','0'*64,fail=True)
        assert not (work/'result.txt').exists()
        cli('export','--sha256',r['sha256'])
        assert (work/'result.txt').read_text()==expected
        cli('export','--sha256',r['sha256'],fail=True)
        assert cli('delete')['state']=='deleted'
        cli('result',fail=True)
        assert cli('revoke')['state']=='revoked'
        invalid={
            'truncated':b'\0asm\x01\x00\x00\x00\xff',
            'spin':bytes.fromhex('0061736d0100000001090160047f7f7f7f017f030201000503010001071702066d656d6f727902000a6f72616e67655f72756e00000a0b01090003400c000b41000b'),
            'imports':bytes.fromhex('0061736d01000000010401600000020c0103656e76046f70656e0000'),
        }
        for name,body in invalid.items():
            control('pair')
            program=root/f'{name}.wasm'
            program.write_bytes(body)
            d=root/name
            review=prepare(hello,program,['readme.txt'],0,'',directory=d)
            auth=cli('upload','--approve',review['upload'],directory=d)
            cli('execute','--approve',auth['execute'],directory=d)
            limit=time.monotonic()+12
            while time.monotonic()<limit:
                state_now=cli('result',directory=d)['state']
                if state_now=='failed':break
                assert state_now in ('queued','running')
                time.sleep(.2)
            assert state_now=='failed',state_now
            cli('revoke',directory=d)
        status=control('status')
        assert not status['workspace_active'] and not status['peers'] and not status['quarantined']
    with sqlite3.connect((state/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT count(*) FROM workspace_parts').fetchone()==(0,)
        assert db.execute('SELECT count(*),count(manifest),count(output),count(lease) FROM workspaces').fetchone()==(4,0,0,0)
    print(json.dumps(dict(passed=True,module_sha256=hashlib.sha256(module.read_bytes()).hexdigest(),
        resumed_upload=True,server_restarts=2,part_bytes=len(text.encode()),cross_peer_denied=True,
        export_verified=True,immutable_export=True,rejected=list(invalid),retained_payloads=0)))


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    p=argparse.ArgumentParser()
    p.add_argument('--binary',type=Path,required=True)
    p.add_argument('--module',type=Path,required=True)
    group=p.add_mutually_exclusive_group(required=True)
    group.add_argument('--runtime',type=Path)
    group.add_argument('--config',type=Path)
    a=p.parse_args()
    if a.runtime:
        folder=a.runtime.resolve(strict=True)
        build=json.loads((folder/'build.json').read_text())
        cfg=dict(executable=str(folder/'build/bin/llama-server'),executable_sha256=build['executable_sha256'],
                 model=str(folder/(S['MODEL']+'.gguf')))
    else:
        cfg=json.loads(a.config.read_bytes())
    cfg.update(bind='127.0.0.1:0',allow_private_lan=False)
    with tempfile.TemporaryDirectory(dir='/private/tmp' if sys.platform=='darwin' else '/tmp',prefix='oa-ws-') as tmp:
        exercise(Path(tmp),a.binary.resolve(strict=True),cfg,a.module.resolve(strict=True))
