"""Ubuntu build and activation. No root privileges, device enrollment or network downloads."""
from pathlib import Path
import fcntl
import hashlib
import json
import os
import re
import runpy
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time

ROOT=Path.home()/'.local/share/orange-agent-dev'
LIVE=ROOT.parent/'orange-personal'
SRC=ROOT/'src'
TOOLS=ROOT/'tools'
UNIT='orange-personal.service'
RELEASES=ROOT/'releases'
NODE='node'
ENTRY='linux-node.py'
CURRENT=ROOT/'current'
PREVIOUS=ROOT/'previous'
PENDING=ROOT/'switch.json'


def require(ok, why):
    if not ok:
        raise RuntimeError(why)


def cmd(*argv, timeout=45, **kw):
    return subprocess.check_output(argv,timeout=timeout,**kw)


def sha(file):
    require(file.is_file() and not file.is_symlink(),file.name+' missing or linked')
    with file.open('rb') as stream:
        return hashlib.file_digest(stream,'sha256').hexdigest()


def write(path, data, mode=0o600):
    with tempfile.NamedTemporaryFile(dir=path.parent,delete=False) as f:
        f.write(data)
        os.fchmod(f.fileno(),mode)
        f.flush()
        os.fsync(f.fileno())
    os.replace(f.name,path)
    fd=os.open(path.parent,os.O_DIRECTORY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def save(path,obj):
    write(path,json.dumps(obj,sort_keys=True,indent=2).encode()+b'\n')


def source(key):
    incoming=ROOT/'incoming'
    require(sha(incoming/'inputs.json')==key,'Source changed while syncing')
    manifest=json.loads((incoming/'inputs.json').read_bytes())
    for name,digest in manifest['files'].items():
        f=incoming/name
        require(name.startswith(('server/','desktop/')) and '..' not in Path(name).parts
                and f.resolve()==f and sha(f)==digest,'Wrong incoming file '+name)
    # Update only owned build sources, retaining Cargo and Flutter build caches.
    old=ROOT/'inputs.json'
    if old.exists():
        prior=json.loads(old.read_bytes())['files']
        for name in prior.keys()-manifest['files'].keys():
            f=SRC/name
            require(f.resolve()==f and SRC in f.parents,'Unexpected source')
            if f.exists():
                require(sha(f)==prior[name],'Untracked remote edits')
                f.unlink()
    for name,digest in manifest['files'].items():
        dest=SRC/name
        require(dest.resolve()==dest,'Linked source')
        if dest.exists() and sha(dest)==digest:
            continue
        dest.parent.mkdir(parents=True,exist_ok=True)
        content=(incoming/name).read_bytes()
        require(hashlib.sha256(content).hexdigest()==digest,'Source changed during copy')
        write(dest,content)
    write(old,(incoming/'inputs.json').read_bytes())
    require(sha(old)==key,'Concurrent source update')
    return manifest


def environment(version):
    return dict(HOME=str(Path.home()),LANG='C.UTF-8',LC_ALL='C.UTF-8',
        PATH=f'{TOOLS}/rust-{version}/bin:{TOOLS}/flutter/bin:{TOOLS}:/usr/bin:/bin',
        CARGO_NET_OFFLINE='true',CARGO_BUILD_JOBS='4',CARGO_INCREMENTAL='true',
        CARGO_PROFILE_DEV_DEBUG='0', CARGO_HOME=str(ROOT/'cache/cargo'),
        RUSTUP_HOME=str(TOOLS/'rustup-home'),RUSTUP_TOOLCHAIN=version,
        PUB_CACHE=str(ROOT/'cache/pub'),FLUTTER_SUPPRESS_ANALYTICS='true',
        DART_SUPPRESS_ANALYTICS='true',DASH__SUPPRESS_ANALYTICS='true',
        XDG_CONFIG_HOME=str(ROOT/'cache/config'),PROTOC=str(TOOLS/'protoc'))


def compile_step(tag,args,cwd,env):
    print('Building',tag,flush=True)
    log=ROOT/(tag+'.log')
    with log.open('wb') as f:
        result=subprocess.run(args,env=env,cwd=cwd,stdout=f,stderr=subprocess.STDOUT,timeout=1800)
    if result.returncode:
        print(log.read_text(errors='replace')[-2200:],file=sys.stderr)
        raise RuntimeError('Failed '+tag)
    print('PASS',tag,flush=True)


def build_node():
    env=environment('1.97.1')
    require(cmd('rustc','-V',env=env).startswith(b'rustc 1.97.1 '),'Node compiler changed')
    require(cmd('protoc','--version',env=env).strip()==b'libprotoc 36.2','protoc mismatch')
    env['CARGO_TARGET_DIR']=str(ROOT/'build/node')
    compile_step('node',['cargo','build','--offline','--locked','-p','orange-worker',
                         '--bin','orange-personal-node'],SRC/'server',env)
    return ROOT/'build/node/debug/orange-personal-node'


def build_app():
    env=environment('1.98.1')
    # Flutter's hooks preserve PATH but filter Cargo/Rustup environment variables.
    # Keep their caches private and the exact real rustup executable in the chain.
    import shlex
    bindir=TOOLS/'hooks-bin'
    bindir.mkdir(exist_ok=True)
    keep=('RUSTUP_HOME','RUSTUP_TOOLCHAIN','CARGO_HOME','CARGO_NET_OFFLINE','CARGO_BUILD_JOBS','PROTOC')
    launcher='#!/bin/sh\nset -eu\n'+''.join('export '+k+'='+shlex.quote(env[k])+'\n' for k in keep)
    launcher+='exec '+shlex.quote(str(TOOLS/'rustup'))+' "$@"\n'
    write(bindir/'rustup',launcher.encode(),0o700)
    env['PATH']=str(bindir)+':'+env['PATH']
    require(cmd('rustc','-V',env=env).startswith(b'rustc 1.98.1 '),'Desktop compiler changed')
    rev=cmd('git','-C',TOOLS/'flutter','rev-parse','HEAD').decode().strip()
    pin=json.loads((SRC/'desktop/config/flutter.lock.json').read_bytes())
    require(rev==pin['framework_revision'],'Flutter revision mismatch')
    app=SRC/'desktop/apps/desktop'
    flutter=['flutter','--suppress-analytics','--no-version-check']
    compile_step('pub',flutter+['pub','get','--offline','--enforce-lockfile'],app,env)
    compile_step('desktop',flutter+['build','linux','--release','--no-pub'],app,env)
    return app/'build/linux/x64/release/bundle'


def main():
    os.umask(0o077)
    require(os.getuid()!=0 and Path.cwd()==ROOT and ROOT.stat().st_uid==os.getuid()
            and not ROOT.stat().st_mode&0o077,'Invalid build account')
    action,key=sys.argv[1:]
    with (ROOT/'deploy.lock').open('a') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        for directory in (SRC,RELEASES,ROOT/'build'):
            directory.mkdir(exist_ok=True)
            require(directory.resolve()==directory,'Linked directory')
        if action in ('node','desktop'):
            manifest=source(key)
            if action=='desktop':
                print(build_app())
                return
            node=build_node()
            print('Node SHA-256',sha(node))
            return
        else:
            raise ValueError('Bad action')


if __name__=='__main__':
    main()
