"""Kill only this test's disposable node. Confirm VM exit and no retry after recovery."""
import argparse
import json
import os
from pathlib import Path
import runpy
import select
import selectors
import subprocess
import sys
import tempfile
import time

HERE=Path(__file__).resolve().parent
S=runpy.run_path(str(HERE/'check-scheduled-node.py'))


def test(root,node,cfg,vm,pin):
    client=root/'client'
    state=root/'state'
    state.mkdir()
    config=state/'config.json'
    config.write_text(json.dumps(cfg))
    path=root/'project'
    src=path/'src'
    src.mkdir(parents=True)
    (src/'lib.rs').write_text('mod worker; #[test] fn task(){worker::sleep()}')
    (src/'worker.rs').write_text('pub fn sleep(){std::thread::sleep(std::time::Duration::from_secs(90))}')
    def cli(*actions,fail=False):
        item=subprocess.run([sys.executable,'-I',HERE.parent/'distribution/personal/workspace.py',client,*actions],
                            capture_output=True,timeout=15)
        if fail:
            assert item.returncode!=0
            return
        assert item.returncode==0,actions[0]
        return json.loads(item.stdout)
    cargo=pin==runpy.run_path(str(HERE.parent/'distribution/personal/workspace.py'))['CARGO_PIN']
    if cargo:
        (path/'Cargo.toml').write_text("[package]\nname='probe'\nversion='0.1.0'\nedition='2024'\n")
        (path/'Cargo.lock').write_text("version=4\n[[package]]\nname='probe'\nversion='0.1.0'\n")
    mode='--cargo-vm' if cargo else '--rust-vm'
    command=[node,config,state,'--workspaces','--pair',mode,vm]
    mismatch=subprocess.run([*command,'0'*64],capture_output=True,timeout=15)
    assert mismatch.returncode!=0 and not (state/'pair.json').exists()
    process=subprocess.Popen([*command,pin],stdout=subprocess.PIPE,cwd=root)
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(process.stdout,selectors.EVENT_READ)
            assert selector.select(30)
            hello=json.loads(process.stdout.readline())
        cfg['bind']=hello['endpoint'].removeprefix('https://')
        offer=json.loads((state/'pair.json').read_bytes())
        token=cli('prepare','--offer',state/'pair.json','--source',path,'--device',hello['device'],
                  '--endpoint',hello['endpoint'],mode,pin,*([] if cargo else ['src/worker.rs']))['upload']
        auth=cli('upload','--approve',token)['execute']
        assert cli('execute','--approve',auth)['state']=='queued'
        child=None
        for _ in range(150):
            for task in Path('/proc',str(process.pid),'task').glob('*/children'):
                try:
                    for pid in task.read_text().split():
                        if (Path('/proc')/pid/'exe').readlink()==vm/'qemu':
                            child=int(pid)
                except FileNotFoundError:
                    continue
            if child:break
            time.sleep(.1)
        assert child and cli('result')['state']=='running'
        handle=os.pidfd_open(child)
        try:
            dead=select.poll()
            dead.register(handle,select.POLLIN)
            assert not dead.poll(1000)
            process.kill()
            assert process.wait(5)==-9
            assert dead.poll(5000),'guest not reaped on node termination'
        finally:
            os.close(handle)
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(5)
    options={'cargo' if cargo else 'vm':(vm,pin)}
    with S['running'](node,state,cfg,offer,workspaces=True,**options):
        assert cli('result')['state']=='unknown'
        cli('execute','--approve',auth,fail=True)
        time.sleep(1.5)
        assert cli('result')['state']=='unknown'
        assert cli('delete')['state']=='deleted' and cli('revoke')['state']=='revoked'
    print('VM_CRASH pinDriftDenied=true qemuExited=true state=unknown replayDenied=true deleted=true revoked=true')


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    for name in ('vm','binary','config'):
        parser.add_argument('--'+name,required=True,type=Path)
    parser.add_argument('--pin',required=True)
    args=parser.parse_args()
    cfg=json.loads(args.config.read_bytes())
    cfg.update(bind='127.0.0.1:0',allow_private_lan=False)
    with tempfile.TemporaryDirectory(prefix='oa-vm-interrupt-') as directory:
        test(Path(directory),args.binary.resolve(),cfg,args.vm.resolve(),args.pin)
