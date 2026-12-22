#!/usr/bin/env python3
"""Forward the app's pinned toolchain through Flutter hooks which filter environment variables."""
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import tomllib

def pinned_run(root, command, *, cwd, environ):
    pin=tomllib.loads((root/'crates/desktop-bridge/rust-toolchain.toml').read_text())['toolchain']['channel']
    rustup=shutil.which('rustup',path=environ.get('PATH'))
    if not rustup or not command:
        raise SystemExit('Run in the desktop checkout with the intended build command')
    with tempfile.TemporaryDirectory(prefix='orange-host-') as tmp:
        wrapper=Path(tmp)/'rustup'
        wrapper.write_text('#!/bin/sh\nexport CARGO_NET_OFFLINE=true RUSTUP_TOOLCHAIN='+shlex.quote(pin)+'\nexec '+shlex.quote(rustup)+' "$@"\n')
        wrapper.chmod(0o700)
        env=dict(environ,RUSTUP_TOOLCHAIN=pin,CARGO_NET_OFFLINE='true',PATH=tmp+os.pathsep+environ['PATH'])
        return subprocess.run(command,env=env,cwd=cwd).returncode

def main():
    raise SystemExit(pinned_run(Path.cwd(),sys.argv[1:],cwd=Path.cwd(),environ=os.environ))
if __name__=='__main__':
    main()
