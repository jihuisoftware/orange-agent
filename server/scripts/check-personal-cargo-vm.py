"""Exercise real V3 approvals and reboot-safe uploads on a disposable loopback node."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

HERE=Path(__file__).resolve().parent
S=runpy.run_path(str(HERE/'check-scheduled-node.py'))
TOOL=HERE.parent/'distribution/personal/workspace.py'
PIN=runpy.run_path(str(TOOL))['CARGO_PIN']


@contextmanager
def edit(path,transform):
    before=path.read_bytes()
    path.write_bytes(transform(before))
    try:yield
    finally:path.write_bytes(before)


def exercise(tmp,node,cfg,vm,sample):
    state=tmp/'node'
    state.mkdir()
    src=tmp/'workspace'
    shutil.copytree(sample,src)
    lock=src/'Cargo.lock'
    manifest=src/'Cargo.toml'
    source=src/'crates/labels/src/lib.rs'
    second=src/'crates/review/src/lib.rs'
    other=src/'crates/review/tests/rules.rs'
    original={n:n.read_bytes() for n in (source,second)}
    opt=dict(workspaces=True,cargo=(vm,PIN))
    def control(op):return json.loads(subprocess.check_output([node,'--control',state,op],timeout=12))
    def cli(*args,fail=False,root=None):
        result=subprocess.run([sys.executable,'-I',TOOL,root or client,*args],capture_output=True,timeout=30)
        if fail:
            assert result.returncode!=0,args[0]
            return
        assert result.returncode==0,(args[0],result.stderr[-220:])
        return json.loads(result.stdout)
    def prepare(delay=0,**options):
        return cli('prepare','--offer',state/'pair.json','--device',offer['device'],'--endpoint',offer['endpoint'],
                   '--source',src,'--cargo-vm',PIN,'--delay',str(delay),**options)
    def wait(phase):
        deadline=time.monotonic()+55
        while time.monotonic()<deadline:
            view=cli('result')
            if view['state']==phase:return view
            assert view['state'] in ('queued','running'),view['state']
            time.sleep(.25)
        raise TimeoutError(phase)
    def submit():
        control('pair')
        token=prepare()['upload']
        auth=cli('upload','--approve',token)['execute']
        assert cli('execute','--approve',auth)['state']=='queued'
    def report(expected,passed,failed,ignored=0):
        received=wait('completed')
        assert received['verdict']==expected and received['tests_passed']==(expected=='passed')
        data=json.loads(received['result'])
        assert (data['passed'],data['failed'],data['ignored'])==(passed,failed,ignored)
        assert hashlib.sha256(received['result'].encode()).hexdigest()==received['sha256']
        print('CARGO_REPORT',expected,passed,failed,ignored,flush=True)
        return received

    client=tmp/'disabled'
    with S['running'](node,state,cfg,workspaces=True) as (offer,_):
        assert control('status')['cargo_vm'] is None
        cli('upload','--approve',prepare()['upload'],fail=True)
        cli('revoke')
    with S['running'](node,state,cfg,**opt) as (offer,_):
        assert control('status')['cargo_vm']==PIN
        with edit(lock,lambda data:data.replace(b'1.0.18',b'1.0.19')):
            prepare(root=tmp/'bad-lock',fail=True)
        client=tmp/'original'
        review=prepare(20)
        paths=[p['name'] for p in review['workspace']['files']]
        assert len(paths)==7 and paths[0]=='Cargo.lock'
        token=review['upload']
        cli('upload','--approve','0'*64,fail=True)
        one=cli('upload','--approve',token,'--limit','3')
        assert one['received']==[0,1,2] and 'execute' not in one
    with S['running'](node,state,cfg,offer,**opt) as (_,send):
        with edit(lock,lambda data:data+b'\n'):
            cli('upload','--approve',token,fail=True)
        ready=cli('upload','--approve',token)
        assert ready['uploaded']==5 and ready['received']==list(range(8))
        control('pair')
        _,peer=S['pair'](json.loads((state/'pair.json').read_bytes()),send)
        send('GET','/v3/workspaces/'+ready['id'],peer,status=404)
        send('DELETE','/v1/device',peer,status=204)
        cli('execute','--approve',token,fail=True)
        with edit(manifest,lambda data:data+b'\n'):
            cli('execute','--approve',ready['execute'],fail=True)
        assert cli('execute','--approve',ready['execute'])['state']=='queued'
        cli('execute','--approve',ready['execute'],fail=True)
    with S['running'](node,state,cfg,offer,**opt):
        result=report('test_failed',2,2)
        other.write_bytes(other.read_bytes()+b'\n')
        cli('result',fail=True)
        other.write_bytes(other.read_bytes()[:-1])
        extra=other.with_name('extra.rs')
        extra.write_text('#[test] fn extra(){}')
        cli('result',fail=True)
        extra.unlink()
        cli('export','--sha256','0'*64,fail=True)
        cli('export','--sha256',result['sha256'])
        cli('delete')
        cli('revoke')
        print('CARGO_RESUME stored=3 uploaded=5 restarts=2 peerDenied=true driftDenied=true replayDenied=true',flush=True)
        source.write_text('pub fn normalize_label(value:&str)->String{value.trim().to_lowercase()}')
        second.write_text('pub fn needs_review(value:&str)->bool{value.trim().is_empty()}')
        client=tmp/'correct'
        submit()
        report('passed',4,0)
        cli('revoke')
        client=tmp/'diagnostic'
        with edit(source,lambda data:data+b'\nfn bad()->u32{"bad"}'):
            submit()
            failure=report('compile_error',0,0)
            assert 'E0308' in failure['result']
            cli('revoke')
        client=tmp/'ignored'
        with edit(other,lambda data:data.replace(b'#[test]',b'#[test] #[ignore]',1)):
            submit()
            report('incomplete',3,0,1)
            cli('revoke')
        for op in ('delete','revoke'):
            client=tmp/op
            with edit(other,lambda data:data+b'\n#[test] fn slow(){std::thread::sleep(std::time::Duration::from_secs(70));}'):
                submit()
                wait('running')
                time.sleep(3)
                assert control('status')['workspace_active']
                assert cli(op)['state'] in ('deleted','revoked')
                for _ in range(40):
                    if not control('status')['workspace_active']:break
                    time.sleep(.12)
                assert not control('status')['workspace_active'] and not control('status')['quarantined']
                cli('result',fail=True)
                if op=='delete':cli('revoke')
        for path,data in original.items():path.write_bytes(data)
    with sqlite3.connect((state/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute('SELECT count(*) FROM workspace_parts').fetchone()==(0,)
        assert db.execute("SELECT count(*) FROM workspaces WHERE state!='deleted' OR output IS NOT NULL OR lease IS NOT NULL OR manifest IS NOT NULL").fetchone()==(0,)
        assert db.execute("SELECT count(*) FROM peers WHERE revoked=0").fetchone()==(0,)
    print('CARGO_CLEAN activePeers=0 parts=0 leases=0 outputs=0',flush=True)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    p=argparse.ArgumentParser()
    for name in ('binary','config','vm','sample'):p.add_argument('--'+name,type=Path,required=True)
    a=p.parse_args()
    cfg=json.loads(a.config.read_bytes())
    cfg.update(bind='127.0.0.1:0',allow_private_lan=False)
    with tempfile.TemporaryDirectory(prefix='oa-remote-cargo-') as folder:
        exercise(Path(folder),a.binary.resolve(strict=True),cfg,a.vm.resolve(strict=True),a.sample.resolve(strict=True))
