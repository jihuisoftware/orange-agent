#!/usr/bin/env python3.12
"""Three real Flutter clients against the pinned Linux test fixture, over private forwarded TLS."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import selectors
import subprocess
import tarfile
import tempfile
from urllib.parse import urlsplit
from environment import APP,ROOT,tool_environment


def run(args,root,config):
    env,tools=tool_environment()
    assert re.fullmatch(r'[a-zA-Z0-9_][a-zA-Z0-9_.@-]+',args.host)
    assert re.fullmatch(r'/var/tmp/oa-project\.[A-Za-z0-9]+/kit',args.remote)
    assert args.socket.is_socket() and args.socket.stat().st_uid==os.getuid()
    assert hashlib.sha256(args.package.read_bytes()).hexdigest()==config['producer_archive_sha256']
    src=root/'domain/src'
    src.mkdir(parents=True)
    with tarfile.open(args.package) as kit:
        for name in ('lib.rs','identity.rs','price_units.rs'):
            (src/name).write_bytes(kit.extractfile('crates/domain/src/'+name).read())
    if args.case=='compile_error':
        with (src/'lib.rs').open('a') as f:f.write('\nfn invalid_result()->u16{"fail"}\n')
    if args.case=='test_failed':
        with (src/'lib.rs').open('a') as f:f.write('\n#[test] fn expected_failure(){assert_eq!(3,7);}\n')
    if args.case=='incomplete':
        (src/'lib.rs').write_text('mod identity; mod price_units;')
        for name in ('identity','price_units'):(src/(name+'.rs')).write_text('pub fn value()->u8{42}')
    (src/'local.rs').write_text('not part of this project')
    (src/'.env').write_text('private fixture')
    pin=config['rust_vm_sha256']
    ssh=['ssh','-S',str(args.socket),'-o','BatchMode=yes','-o','StrictHostKeyChecking=yes','-o','ConnectTimeout=8']
    # The reviewed Linux fixture creates an ephemeral state dir and loopback-only node.
    process=subprocess.Popen([*ssh,args.host,'cd '+args.remote+' && exec python3 -I scripts/check-rust-vm-link.py --agent --pin '+pin],
                             stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
    def reply(timeout):
        with selectors.DefaultSelector() as sel:
            sel.register(process.stdout,selectors.EVENT_READ)
            assert sel.select(timeout),'timeout waiting for Linux node'
        line=process.stdout.readline()
        assert line,'Linux node stopped'
        return line.strip()
    def send(value):
        process.stdin.write(value+'\n')
        process.stdin.flush()
    try:
        offer=json.loads(reply(45))
        addr=urlsplit(offer['endpoint'])
        assert addr.hostname=='127.0.0.1' and addr.scheme=='https'
        (root/'pair.json').write_text(json.dumps(offer))
        route=f'127.0.0.1:{addr.port}:127.0.0.1:{addr.port}'
        env.update(ORANGE_RUN_ROOT=str(root),ORANGE_RUN_BRIDGE=str(args.bridge.resolve(strict=True)),
                   ORANGE_RUN_DEVICE=offer['device'],ORANGE_RUN_ENDPOINT=offer['endpoint'],
                   ORANGE_RUST_PIN=pin,ORANGE_TEST_VERDICT=args.case)
        @contextlib.contextmanager
        def link():
            def mode(op):
                subprocess.run([*ssh,'-O',op,'-L',route,args.host],check=True,timeout=15)
            mode('forward')
            try:yield
            finally:mode('cancel')
        def client(stage):
            with link():
                subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                                '--reporter','expanded','acceptance/rust_workspace_test.dart'],
                               cwd=APP,env=dict(env,ORANGE_RUN_STAGE=stage),timeout=90,check=True)
        client('create')
        (root/'pair.json').unlink()
        client('execute')
        send('offline')
        answer=json.loads(reply(85))
        assert re.fullmatch('[0-9a-f]{64}',answer['sha'])
        env['ORANGE_EXPECTED_REPORT']=answer['sha']
        client('collect')
        send('verify')
        assert reply(15)=='purged'
        assert process.wait(30)==0
        print('KVM_UI',json.dumps(dict(verdict=args.case,flutter_processes=3,profile=pin,report=answer['sha'],
              disconnected_during_run=True,ssh_management=True,deleted=True,revoked=True)),flush=True)
    finally:
        process.stdin.close()
        if process.poll() is None:process.wait(40)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--case',choices=['passed','compile_error','test_failed','incomplete'],required=True)
    parser.add_argument('--host',required=True)
    parser.add_argument('--remote',required=True)
    parser.add_argument('--socket',type=Path,required=True)
    parser.add_argument('--package',type=Path,required=True)
    parser.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-vm-ui-') as folder:
        run(parser.parse_args(),Path(folder),json.loads((ROOT/'config/owned-workspace.lock.json').read_bytes()))
