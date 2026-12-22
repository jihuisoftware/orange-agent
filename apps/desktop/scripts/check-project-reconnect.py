#!/usr/bin/env python3.12
"""Disposable local runner with a real terminal and two separate user intents."""
import argparse
import os
from pathlib import Path
import pty
import re
import select
import shutil
import socket
import subprocess
import tempfile
import time

ROOT=Path(__file__).resolve().parents[1]


def check(binary):
    with tempfile.TemporaryDirectory(prefix='oa-desk-link-',dir='/private/tmp') as work:
        kit=Path(work)
        launcher=kit/'Orange-Project.command'
        shutil.copyfile(ROOT/'scripts/Orange-Project.command',launcher)
        shutil.copyfile(binary,kit/'orange-project')
        (kit/'orange-project').chmod(0o700)
        project=kit/'examples/rust'
        (project/'src').mkdir(parents=True)
        (project/'Cargo.toml').write_text('[package]\nname="fixture"\nversion="0.1.0"\nedition="2021"\n')
        (project/'src/lib.rs').write_text('pub fn identity(x:u32)->u32{x}\n')
        cargo=Path(subprocess.check_output(['rustup','which','--toolchain','1.98.1','cargo'],text=True).strip())
        env=dict(HOME=work,PATH=os.defpath,ORANGE_CARGO=str(cargo),CARGO_NET_OFFLINE="true",LANG="en_US.UTF-8")
        master,slave=pty.openpty()
        try:
            with subprocess.Popen(['/bin/bash',launcher],stdin=slave,stdout=slave,stderr=slave,env=env,cwd=kit) as p:
                def until(pattern):
                    end=time.monotonic()+12
                    raw=b""
                    while time.monotonic()<end and len(raw)<16384:
                        if select.select([master],[],[],.25)[0]:
                            raw+=os.read(master,4096)
                            hit=re.search(pattern,raw)
                            if hit:
                                return hit
                        if p.poll() is not None:break
                    # Never print the terminal buffer, which includes a one-time code.
                    raise RuntimeError('Runner did not reach the expected terminal prompt')
                try:
                    os.write(master,b"1\n10\nt\n")
                    keys=set()
                    for turn in (1,2):
                        port,key=until(rb"OA1-([0-9]{4,5})-([0-9a-f]{48})").groups()
                        assert key not in keys
                        keys.add(key)
                        # Drop the local connection before authentication.
                        with socket.create_connection(('127.0.0.1',int(port)),timeout=3):
                            pass
                        until("仅重新生成配对码".encode())
                        assert not select.select([master],[],[],.2)[0]
                        if turn==2:
                            project.rename(kit/'original')
                            project.mkdir()
                        os.write(master,b"r\n")
                    until("原项目目录已变化".encode())
                    assert p.wait(timeout=4)==1
                    assert not list(project.iterdir())
                    assert not list(kit.rglob('orange-project.json'))
                finally:
                    if p.poll() is None:p.terminate()
        finally:
            os.close(master)
            os.close(slave)
    print("PASS runner requires an explicit reconnect, rotates the one-use code, rejects a replaced directory and writes no report")


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    check(parser.parse_args().binary.resolve(strict=True))
