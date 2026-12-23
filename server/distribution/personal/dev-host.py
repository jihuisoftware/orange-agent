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
    client=SRC/'desktop/apps/desktop'
    pin=json.loads((client/'config/flutter.lock.json').read_bytes())
    require(rev==pin['framework_revision'],'Flutter revision mismatch')
    app=client/'apps/desktop'
    flutter=['flutter','--suppress-analytics','--no-version-check']
    compile_step('pub',flutter+['pub','get','--offline','--enforce-lockfile'],app,env)
    compile_step('desktop',flutter+['build','linux','--release','--no-pub'],app,env)
    return app/'build/linux/x64/release/bundle'



def preflight(target):
    # Verify the build against the original GPU profile on loopback with new
    # state and no peer, inference, or access to the user's task database.
    launcher=runpy.run_path(str(target/ENTRY))
    for path,pin in launcher['BACKEND'].items():
        require(sha(Path(path))==pin,'Unexpected backend')
    cfg=json.loads((LIVE/'config.json').read_bytes())
    host,port=cfg['bind'].split(':')
    require(launcher['config'](host,int(port),cfg['nvidia']['uuid'])==cfg,'Unrecognized profile')
    for name,pin in launcher['PINS'].items():
        if name!=NODE:
            require(sha(LIVE/name)==pin,'Local model or launcher changed')
    cfg.update(bind='127.0.0.1:0',allow_private_lan=False)
    with tempfile.TemporaryDirectory(dir='/tmp',prefix='oa-dev-') as temp:
        state=Path(temp)
        save(state/'temp.json',cfg)
        proc=subprocess.Popen([target/NODE,state/'temp.json',state],stdout=subprocess.DEVNULL)
        try:
            for _ in range(160):
                require(proc.poll() is None,'Probe exited')
                if (state/'owner.sock').exists():
                    break
                time.sleep(.1)
            status=json.loads(cmd(target/NODE,'--control',state,'status',timeout=5))
            require(not status['peers'] and not status['quarantined'] and
                    status['endpoint'].startswith('https://127.0.0.1:') and
                    status['backend']=='nvidia-llama.cpp','Unexpected candidate state')
            cmd(target/NODE,'--control',state,'stop',timeout=5)
            require(proc.wait(timeout=10)==0,'Probe shutdown failed')
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=8)
    print('PASS native GPU node startup and shutdown, loopback only, no jobs')


def inventory(folder):
    return {p.relative_to(folder).as_posix():sha(p) for p in sorted(folder.rglob('*'))
            if p.is_file() and p!=folder/'manifest.json'}


def checked(key):
    require(re.fullmatch(r'[a-f0-9]{64}|initial-[a-f0-9]{16}',key),'Bad release name')
    path=RELEASES/key
    require(path.resolve()==path and path.is_dir(),'Unknown release')
    expected=json.loads((path/'manifest.json').read_bytes())
    require(expected['id']==key and inventory(path)==expected['files'],'Release changed')
    return path


def dependencies(path):
    for p in [path/NODE,path/'app/orange_desktop',path/'app/lib/libflutter_linux_gtk.so']:
        result=cmd('ldd',p).decode()
        require('not found' not in result,'Missing libraries for '+p.name)


def package(key,manifest,node,app):
    if (RELEASES/key).exists():
        checked(key)
        return
    source=SRC/'server/distribution/personal'
    with tempfile.TemporaryDirectory(dir=RELEASES) as temp:
        stage=Path(temp)/'stage'
        stage.mkdir()
        require(not any(p.is_symlink() for p in app.rglob('*')),'Unexpected link in application')
        shutil.copytree(app,stage/'app')
        helper=stage/'app/libexec'
        helper.mkdir(exist_ok=True)
        shutil.copyfile(source/'nearby-pair.py',helper/'nearby-pair.py')
        shutil.copyfile(node,stage/NODE)
        (stage/NODE).chmod(0o700)
        launcher=(source/ENTRY).read_text()
        original=runpy.run_path(str(source/ENTRY))['PINS']['node']
        require(launcher.count(original)==1,'Ambiguous node pin')
        write(stage/ENTRY,launcher.replace(original,sha(stage/NODE)).encode())
        pins=runpy.run_path(str(stage/ENTRY))['PINS']
        require(pins['node']==sha(stage/NODE),'Wrong launcher binding')
        info={i:manifest[i] for i in ('server','desktop','version')}
        info['id']=key
        save(stage/'app/release.json',info)
        dependencies(stage)
        save(stage/'manifest.json',dict(**info,files=inventory(stage)))
        stage.rename(RELEASES/key)
    checked(key)
    print('PASS binary and deployment checks',key[:16],flush=True)


def control(action='status'):
    require(action in ('status','pause','resume'),'Not a service control')
    return json.loads(cmd(LIVE/NODE,'--control',LIVE/'state',action,timeout=8,stderr=subprocess.DEVNULL))


def health():
    require(cmd('systemctl','--user','is-active',UNIT).strip()==b'active','Node inactive')
    s=control()
    require(not s['quarantined'] and s['backend']=='nvidia-llama.cpp','GPU not released or backend changed')
    cfg=json.loads((LIVE/'config.json').read_bytes())
    require(s['endpoint']=='https://'+cfg['bind'],'Endpoint drift')
    return s


def identity(s):
    peers=hashlib.sha256(json.dumps(sorted(s['peers'])).encode()).hexdigest()
    return [s['device'],s['endpoint'],s['backend'],peers,sha(LIVE/'config.json'),
            s.get('model_sha256','74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db')]


def check_optional_access(target,status):
    # These are operator approvals of an exact executable, not preferences.
    # Never rewrite one to authorize a new node on the operator's behalf.
    changed=any(sha(LIVE/name)!=sha(target/name) for name in (NODE,ENTRY))
    for capability in ('workspaces','pool'):
        flag=LIVE/('allow-'+capability)
        exists=os.path.lexists(flag)
        require(exists==bool(status.get(capability)),'Optional grant and running node disagree')
        if not exists:
            continue
        require(not changed,'A new node or launcher needs a separate review of optional grants')
        meta=flag.lstat()
        require(flag.is_file() and not flag.is_symlink() and meta.st_uid==os.getuid()
                and meta.st_nlink==1 and meta.st_mode&0o077==0 and meta.st_size==64
                and flag.read_bytes()==sha(target/NODE).encode(),'Invalid optional grant')
    return not changed


def read_pointer(pointer):
    if not pointer.is_symlink():
        require(not pointer.exists(),'Manual release pointer detected')
        return None
    target=pointer.resolve(strict=True)
    require(target.parent==RELEASES,'Invalid release pointer')
    return target.name


def link(pointer,key):
    if not key:
        if pointer.is_symlink():
            pointer.unlink()
        return
    path=checked(key)
    with tempfile.TemporaryDirectory(dir=ROOT) as temp:
        dest=Path(temp)/'release'
        dest.symlink_to(path)
        os.replace(dest,pointer)


def initial():
    switch=runpy.run_path(str(SRC/'server/distribution/personal/switch-node.py'))
    pins={name:sha(LIVE/name) for name in (NODE,ENTRY)}
    require(pins in [*switch['SOURCES'].values(),switch['NEW']],'Unrecognized existing installation')
    key='initial-'+pins[NODE][:16]
    if not (RELEASES/key).exists():
        with tempfile.TemporaryDirectory(dir=RELEASES) as temp:
            backup=Path(temp)/'backup'
            backup.mkdir()
            for name in (NODE,ENTRY):
                shutil.copy2(LIVE/name,backup/name)
            save(backup/'manifest.json',dict(id=key,files=pins))
            backup.rename(RELEASES/key)
    checked(key)
    return key


def exact(release):
    require(all(sha(LIVE/name)==sha(release/name) for name in (NODE,ENTRY)),
            'Current binary or launcher differs; refusing replacement')


def ready(expected,paused):
    for _ in range(100):
        try:
            s=health()
        except (subprocess.SubprocessError,RuntimeError,ValueError):
            time.sleep(.25)
            continue
        require(identity(s)==expected and s['paused']==paused,'Device, peers or pause state changed')
        return
    raise RuntimeError('Service did not reach healthy state')


def idle(s):
    require(not s.get('active') and not s.get('workspace_active') and not s['quarantined'],
            'Node has active work or outstanding cleanup')
    require(not os.path.lexists(LIVE/'state/pair.json'),'Outstanding pairing; do not rotate its credential')
    import contextlib
    with contextlib.closing(sqlite3.connect((LIVE/'state/node.sqlite').as_uri()+'?mode=ro',uri=True)) as db:
        if db.execute("SELECT 1 FROM sqlite_schema WHERE name='scheduled_runs'").fetchone():
            require(not db.execute("SELECT 1 FROM scheduled_runs WHERE state IN ('queued','running','cancelling') OR plan IS NOT NULL OR answer IS NOT NULL").fetchone(),
                    'Pending schedule or retained result; defer deployment')
        if db.execute("SELECT 1 FROM sqlite_schema WHERE name='workspaces'").fetchone():
            require(not db.execute("SELECT 1 FROM workspaces WHERE state IN ('uploading','queued','running') OR manifest IS NOT NULL OR output IS NOT NULL").fetchone()
                    and not db.execute('SELECT 1 FROM workspace_parts').fetchone(),
                    'Pending workspace or retained result; defer deployment')


def menu(data):
    location=ROOT.parent/'applications/orange-agent.desktop'
    expected=f"""[Desktop Entry]
Type=Application
Name=Orange Agent
Exec={ROOT}/current/app/orange_desktop
Icon=network-workgroup
Terminal=false
Categories=Network;
X-Orange-Managed=personal-dev
""".encode()
    if os.path.lexists(location):
        require(location.is_file() and not location.is_symlink() and location.read_bytes()==expected,
                'Unmanaged desktop entry')
    if data=='validate':
        return
    if data:
        location.parent.mkdir(exist_ok=True)
        write(location,expected)
        cmd('desktop-file-validate',location)
    else:
        location.unlink(missing_ok=True)


def swap(target,expected_keys):
    # Never replace the identity, database, model, config, or service unit.
    check=runpy.run_path(str(SRC/'server/distribution/personal/switch-node.py'))
    state=LIVE/'state'
    check['private'](LIVE)
    check['private'](state)
    check['regular'](state/'node.lock')
    with (state/'node.lock').open('rb') as lock:
        fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
        check['idle'](state)
        extra=state/'studio9/broker.sqlite'
        if os.path.lexists(extra):
            check['private'](extra.parent)
            check['regular'](extra)
            from contextlib import closing
            with closing(sqlite3.connect(extra.as_uri()+'?mode=ro',uri=True)) as broker:
                broker.execute('PRAGMA trusted_schema=OFF')
                require(broker.execute('SELECT state FROM slots').fetchall()==[('idle',)], 'Secondary model not released')
        for name in (NODE,ENTRY):
            require(sha(LIVE/name) in {sha(k/name) for k in expected_keys},'Unexpected deployment input')
        for name in (NODE,ENTRY):
            write(LIVE/name,(target/name).read_bytes(),0o700 if name==NODE else 0o600)
        exact(target)


def service(action):
    cmd('systemctl','--user',action,UNIT,timeout=75)


def restore(plan):
    old,new=checked(plan['before']),checked(plan['after'])
    # An interrupted switch may have completed either of its two atomic copies.
    try:
        s=health()
    except (RuntimeError,subprocess.SubprocessError):
        s=None
    if s:
        require(identity(s)==plan['identity'],'Device or pairing changed, inspect before recovery')
        idle(s)
        if not s['paused']:
            control('pause')
    if not s or not all(sha(LIVE/name)==sha(old/name) for name in (NODE,ENTRY)):
        service('stop')
        swap(old,[old,new])
        service('start')
    ready(plan['identity'],True)
    link(CURRENT,plan['before'])
    link(PREVIOUS,plan['previous'])
    menu((old/'app').is_dir())
    if not plan['paused']:
        control('resume')
    ready(plan['identity'],plan['paused'])
    PENDING.unlink()


def activate(key):
    guard=os.open(LIVE,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        fcntl.flock(guard,fcntl.LOCK_EX|fcntl.LOCK_NB)
        transition(key)
    finally:
        os.close(guard)


def transition(key):
    if PENDING.exists():
        restore(json.loads(PENDING.read_bytes()))
        raise RuntimeError('Recovered previous version; inspect before a new switch')
    target=checked(key)
    before=read_pointer(CURRENT) or initial()
    old=checked(before)
    exact(old)
    status=health()
    if key==before:
        print('Already deployed; no restart')
        report(True)
        return
    if (target/'app').exists():
        dependencies(target)
        preflight(target)
    same_node=check_optional_access(target,status)
    menu('validate')
    idle(status)
    plan=dict(before=before,after=key,previous=read_pointer(PREVIOUS),identity=identity(status),paused=status['paused'])
    save(PENDING,plan)
    try:
        if not plan['paused']:
            control('pause')
        paused=health()
        require(paused['paused'] and identity(paused)==plan['identity'],'Admission fence not established')
        idle(paused)
        require(check_optional_access(target,paused)==same_node,'Node files changed during preflight')
        if not same_node:
            service('stop')
            swap(target,[old])
            service('start')
        else:
            # Preserve the running service, operator grants and model ownership
            # when only desktop files change. Recovery uses the original pointers.
            exact(target)
        ready(plan['identity'],True)
        check_optional_access(target,health())
        menu((target/'app').is_dir())
        link(PREVIOUS,before)
        link(CURRENT,key)
        if not plan['paused']:
            control('resume')
        ready(plan['identity'],plan['paused'])
    except BaseException:
        restore(plan)
        raise
    PENDING.unlink()
    print('PASS device, endpoint, existing pairings and pause state preserved')
    report(True)


def rollback():
    if PENDING.exists():
        activate(json.loads(PENDING.read_bytes())['before'])
        return
    key=read_pointer(PREVIOUS)
    require(key,'No rollback target')
    activate(key)


def report(verify):
    key=read_pointer(CURRENT)
    if key and verify:
        path=checked(key)
        exact(path)
        if (path/'app').exists():
            dependencies(path)
    status=health()
    print(json.dumps(dict(release=key,previous=read_pointer(PREVIOUS),healthy=True,
        paired=len(status['peers']),active=status['active'] is not None,paused=status['paused'],
        pending_switch=PENDING.exists(),backend=status['backend'],node=sha(LIVE/NODE),
        pool=status.get('pool',False),pool_nine=status.get('pool_nine',False),
        workspaces=status.get('workspaces',False)),sort_keys=True))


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
        if action in ('node','desktop','build','deploy'):
            manifest=source(key)
            if action=='desktop':
                print(build_app())
                return
            node=build_node()
            print('Node SHA-256',sha(node))
            if action=='node':
                return
            package(key,manifest,node,build_app())
            if action=='deploy':
                activate(key)
        elif action=='rollback':
            rollback()
        elif action in ('status','verify'):
            report(action=='verify')
        else:
            raise ValueError('Bad action')


if __name__=='__main__':
    main()
