#!/usr/bin/env python3.12
"""Disposable real package tests. Approval is limited to these owned test fixtures."""
from pathlib import Path
import os
import json
import subprocess
import sys
import shutil
import socket
import tempfile
import hashlib

ROOT = Path(__file__).resolve().parents[1]


def run(bin_path, root, base):
    env = dict(os.environ, HOME=str(base/'home'), ORANGE_EXPORT_REPORT='1')
    def call(action, *args, expected=0):
        r = subprocess.run([bin_path,action,root,*args],env=env, text=True,
                           capture_output=True,timeout=250, cwd=base)
        if r.returncode != expected:
            raise RuntimeError(f'{action}: {r.returncode} {r.stderr[-1400:]}')
        return r.stdout

    def contents():
        return {str(p.relative_to(root)): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in root.rglob('*') if p.is_file() and p.name!='orange-project.json'}

    def report():
        return json.loads((root/'orange-project.json').read_text())

    if root.name=='rust':
        sentinel=base/'outside.txt'
        sentinel.write_text('not part of the project')
        with socket.socket() as listener:
            listener.bind(('127.0.0.1',0))
            listener.listen()
            port=listener.getsockname()[1]
            probe=root/'tests/isolation.rs'
            probe.write_text(f'''#[test] fn isolation() {{
                assert!(std::fs::read_to_string("{sentinel}").is_err());
                assert!(std::fs::write("{sentinel}", "edited").is_err());
                assert!(std::net::TcpStream::connect("127.0.0.1:{port}").is_err());
            }}''')
            call('check', expected=1)
            assert report()['baseline']['passed']==1 and report()['baseline']['failed']==2
            assert sentinel.read_text()=='not part of the project'
            probe.unlink()
            print('PASS outside read/write and active loopback connection denied',flush=True)
    before = contents()
    call('check',expected=1)
    assert report()['baseline']['failed']==2
    assert contents()==before
    call('plan')
    r=report()
    assert r['phase']=='proposed' and r['verified']['passed']==2
    assert contents()==before and r['diff'].count('diff --git ')==2
    approval=r['receipt']
    call('apply','0'*64,expected=2)
    test=next((root/('tests' if root.name=='rust' else 'test')).iterdir())
    old=test.read_bytes()
    test.write_bytes(old+b'\n')
    call('apply',approval,expected=2)
    test.write_bytes(old)
    assert contents()==before
    call('apply',approval)
    changed=contents()
    assert sum(before[p]!=changed[p] for p in before)==2
    assert test.read_bytes()==old
    call('apply',approval,expected=2)
    undo=report()['receipt']
    assert report()['phase']=='applied' and report()['verified']['passed']==2
    src=root/next(k for k in before if before[k]!=changed[k])
    old=src.read_bytes()
    src.write_bytes(old+b'\n')
    call('rollback',undo,expected=2)
    assert src.read_bytes()==old+b'\n'
    src.write_bytes(old)
    call('rollback',undo)
    assert contents()==before and report()['phase']=='reverted'
    call('rollback',undo,expected=2)
    alias=src.parent/src.name.replace('product','also').replace('sum','other')
    if alias!=src and not alias.exists():
        alias.symlink_to(src)
        call('check',expected=2)
        alias.unlink()
    print(f'PASS {root.name}: 0/2 -> 2/2; two files; stale inputs, replay, rollback, symlink',flush=True)


if __name__=='__main__':
    if not __debug__:
        sys.exit('Tests require assertions')
    binary=Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-pkg-test-') as folder:
        base=Path(folder)
        (base/'home').mkdir(mode=0o700)
        for language in ('rust','dart'):
            source=ROOT/'examples/project-checks'/language
            p=base/language
            shutil.copytree(source,p)
            run(binary,p,base)
