"""Disposable node, real KVM guests, private fixtures only. No installed service changes."""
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

HERE=Path(__file__).resolve().parent
S=runpy.run_path(str(HERE/'check-scheduled-node.py'))
CLI=HERE.parent/'distribution/personal/workspace.py'


def exercise(root,node,cfg,vm,pin):
    state=root/'node'
    state.mkdir()
    source=root/'crate'
    src=source/'src'
    src.mkdir(parents=True)
    lib=src/'lib.rs'
    part=src/'range.rs'
    part.write_text('pub fn clamp(n: i32) -> i32 { n.clamp(0, 7) }')
    secret=root/'not_uploaded'
    secret.write_text('private host fixture')
    body='''mod range;
#[test] fn bounds(){assert_eq!((range::clamp(-1),range::clamp(25)),(0,7));}
#[test] fn private_guest(){
assert!(!std::path::Path::new("REPLACE").exists());
assert!(!std::path::Path::new("/home/jh").exists());
assert!(std::fs::write("/src/lib.rs","change").is_err());
assert!(std::fs::read_to_string("/proc/self/status").unwrap().contains("Uid:\\t1000\\t1000"));
assert!(std::fs::read_to_string("/proc/net/dev").unwrap().lines().skip(2).all(|s|s.trim_start().starts_with("lo:")));
assert!(std::net::TcpStream::connect("127.0.0.1:1").is_err());
}'''.replace('REPLACE',str(secret))
    lib.write_text(body)
    def control(action):
        return json.loads(subprocess.check_output([node,'--control',state,action],timeout=8))
    def cli(*args,fail=False):
        r=subprocess.run([sys.executable,'-I',CLI,client,*args],capture_output=True,timeout=18)
        if fail:
            assert r.returncode!=0,args[0]
            return
        assert r.returncode==0,(args[0],r.stderr[-240:])
        return json.loads(r.stdout)
    def prepare(digest=pin,delay=0):
        return cli('prepare','--offer',state/'pair.json','--device',hello['device'],
                   '--endpoint',hello['endpoint'],'--source',source,'--rust-vm',digest,
                   '--delay',str(delay),'src/range.rs')['upload']
    def wait_for(*expected):
        start=time.monotonic()
        while time.monotonic()-start<55:
            receipt=cli('result')
            if receipt['state'] in expected:return receipt
            assert receipt['state'] in ('queued','running'),receipt['state']
            time.sleep(.22)
        raise TimeoutError('workspace receipt')
    def submit():
        control('pair')
        approved=prepare()
        token=cli('upload','--approve',approved)['execute']
        assert cli('execute','--approve',token)['state']=='queued'
    client=root/'disabled'
    with S['running'](node,state,cfg,workspaces=True) as (hello,_):
        assert control('status')['rust_vm'] is None
        cli('upload','--approve',prepare(),fail=True)
        cli('revoke')
    client=root/'wrong'
    opts=dict(workspaces=True,vm=(vm,pin))
    with S['running'](node,state,cfg,**opts) as (hello,_):
        assert control('status')['rust_vm']==pin
        cli('upload','--approve',prepare('0'*64),fail=True)
        cli('revoke')
        client=root/'success'
        control('pair')
        token=prepare(delay=12)
        assert cli('upload','--approve',token,'--limit','1')['received']==[0]
    with S['running'](node,state,cfg,hello,**opts) as (_,send):
        lib.write_text(body+' ')
        cli('upload','--approve',token,fail=True)
        lib.write_text(body)
        ready=cli('upload','--approve',token)
        assert ready['uploaded']==1 and ready['received']==[0,1]
        control('pair')
        _,stranger=S['pair'](json.loads((state/'pair.json').read_bytes()),send)
        send('GET','/v3/workspaces/'+ready['id'],stranger,status=404)
        send('DELETE','/v1/device',stranger,status=204)
        cli('execute','--approve',token,fail=True)
        assert cli('execute','--approve',ready['execute'])['state']=='queued'
        cli('execute','--approve',ready['execute'],fail=True)
    with S['running'](node,state,cfg,hello,**opts) as _:
        # Leave the node without a polling client while the scheduled job runs.
        time.sleep(14)
        result=wait_for('completed')
        report=json.loads(result['result'])
        assert result['tests_passed'] and '2 passed; 0 failed' in report['log'],report
        assert secret.read_text()=='private host fixture' and lib.read_text()==body
        cli('export','--sha256','0'*64,fail=True)
        cli('export','--sha256',result['sha256'])
        assert hashlib.sha256((client/'result.txt').read_bytes()).hexdigest()==result['sha256']
        cli('delete')
        cli('revoke')
        print('VM_PASS multi_file=true tests=2 restart=2 source_guard=true other_peer_denied=true no_network_device=true',flush=True)
        for label,code in [('compile_error','mod range; fn bad()->u8{"bad"}'),
                           ('test_failed','mod range; #[test] fn wrong(){assert_eq!(range::clamp(11),11)}'),
                           ('incomplete','mod range;')]:
            client=root/label
            lib.write_text(code)
            submit()
            r=wait_for('completed')
            assert r['verdict']==label and not r['tests_passed'],r
            cli('revoke')
            print('VM_NEGATIVE',label,flush=True)
        for op in ('delete','revoke'):
            client=root/op
            lib.write_text('mod range; #[test] fn slow(){std::thread::sleep(std::time::Duration::from_secs(90));}')
            submit()
            wait_for('running')
            time.sleep(3)
            assert control('status')['workspace_active']
            assert cli(op)['state'] in ('deleted','revoked')
            for _ in range(30):
                if not control('status')['workspace_active']:break
                time.sleep(.15)
            assert not control('status')['workspace_active']
            cli('result',fail=True)
            if op=='delete':cli('revoke')
            print('VM_CANCEL',op,flush=True)
    with sqlite3.connect((state/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
        assert db.execute("SELECT COUNT(*) FROM workspace_parts").fetchone()==(0,)
        assert db.execute("SELECT COUNT(*) FROM workspaces WHERE state!='deleted' OR output IS NOT NULL OR manifest IS NOT NULL OR lease IS NOT NULL").fetchone()==(0,)
    print('VM_CLEAN parts=0 outputs=0 leases=0',flush=True)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    p=argparse.ArgumentParser()
    for arg in ('binary','config','vm'):p.add_argument('--'+arg,type=Path,required=True)
    p.add_argument('--pin',required=True)
    a=p.parse_args()
    config=json.loads(a.config.read_bytes())
    config.update(bind='127.0.0.1:0',allow_private_lan=False)
    with tempfile.TemporaryDirectory(prefix='oa-rust-vm-') as temp:
        exercise(Path(temp),a.binary.resolve(strict=True),config,a.vm.resolve(strict=True),a.pin)
