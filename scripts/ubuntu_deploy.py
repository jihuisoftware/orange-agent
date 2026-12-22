"""Personal development entry point. Remote builds use committed inputs only."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import shutil
import subprocess
import sys
import tempfile
import tomllib

TOP=Path(__file__).resolve().parents[1]
CLIENT=TOP/'apps/desktop'
SERVER=TOP/'server'
REMOTE='.local/share/orange-agent-dev'
RECIPE=SERVER/'distribution/personal'
INDEX='index.crates.io-1949cf8c6b5b557f'


def require(condition,why):
    if not condition:
        raise SystemExit(why)


def sha(file):
    with file.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()


def git(repo,*args):
    return subprocess.check_output(['git','-C',repo,*args])


def version(tree):
    manifest=(tree/'apps/desktop/pubspec.yaml').read_text()
    found=re.findall(r'^version: (\d+\.\d+\.\d+\+\d+)$',manifest,re.M)
    require(len(found)==1,'Expected one desktop version with a build number')
    return found[0]


def local_status():
    def checkout(repo):
        head=git(repo,'rev-parse','HEAD').decode().strip()
        return dict(path=str(repo.relative_to(TOP)),commit=head,
                    branch=git(repo,'branch','--show-current').decode().strip(),
                    changed=bool(git(repo,'status','--porcelain','--','.')))
    return dict(version=version(CLIENT),desktop=checkout(CLIENT),server=checkout(SERVER),
                runtime=json.loads((CLIENT/'config/runtime.lock.json').read_text())['origin_commit'])


def project_tool(directory,coder,stage_only):
    """Use the candidate checkout even if the selected project is another checkout."""
    require(directory is not None,'Use ./dev project macos --root <trusted project>')
    require(not directory.is_symlink(),'Select a real project directory')
    root=directory.resolve(strict=True)
    require(root.is_dir() and root!=root.parent and
            sum((root/name).is_file() for name in ('Cargo.toml','pubspec.yaml'))==1,
            'Select one trusted Cargo or Dart workspace')
    env,tools=runpy.run_path(str(CLIENT/'scripts/environment.py'))['tool_environment']()
    for key in ('ORANGE_EXPORT_REPORT','ORANGE_CODER_GGUF','ORANGE_LLAMA_SERVER','ORANGE_CRATE_DIR'):
        env.pop(key,None)
    env.update(ORANGE_CARGO=str(tools['cargo'].resolve(strict=True)),
               ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve(strict=True)),
               CARGO_NET_OFFLINE='true')
    if coder:
        runtime=Path(os.environ.get('ORANGE_MODEL_RUNTIME',SERVER/'.local/model-runtime'))
        env.update(ORANGE_LLAMA_SERVER=str((runtime/'build/bin/llama-server').resolve(strict=True)),
                   ORANGE_CODER_GGUF=str((runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf').resolve(strict=True)))
    print('本机项目工具',version(CLIENT),root,'启用 0.5B 编程' if coder else '不启动编程模型',flush=True)
    if stage_only:
        return
    # Never run Cargo with the target's CWD or manifest. The helper itself
    # requires independent, live desktop approval before any source mutation.
    target=CLIENT/'target'
    subprocess.run([tools['cargo'],'build','--locked','--offline','-p','orange-desktop-bridge',
                    '--target-dir',target,'--example','orange-project'],cwd=CLIENT,env=env,check=True)
    print('只在自己的桌面输入一次性配对码。可读取项目、比较 Git、隔离测试和审阅修改，写入需单独批准。',flush=True)
    os.chdir(CLIENT)
    helper=target/'debug/examples/orange-project'
    os.execve(helper,[helper,'desk',root],env)


def macos(action,stage_only):
    # Reuse the same validated Flutter, Dart, Cargo and hook paths as packaging.
    env,tools=runpy.run_path(str(CLIENT/'scripts/environment.py'))['tool_environment']()
    flutter=tools['flutter']
    require(flutter.is_file(),'Missing pinned Flutter SDK')
    print('macOS',version(CLIENT),CLIENT,flush=True)
    if stage_only:
        return
    if action=='run':
        running=subprocess.run(['pgrep','-x','orange_desktop'],stdout=subprocess.DEVNULL)
        require(running.returncode==1,'请先正常退出已打开的 Orange Agent，避免同时使用同一份个人资料。')
        command=['run','-d','macos','--no-pub']
    else:
        command=['build','macos','--debug','--no-pub']
    launch=runpy.run_path(str(TOP/'scripts/pinned_build.py'))['pinned_run']
    for args in (['pub','get','--offline','--enforce-lockfile'],command):
        result=launch(CLIENT,[flutter,'--suppress-analytics','--no-version-check',*args],
                      cwd=CLIENT/'apps/desktop',environ=env)
        if result:
            raise SystemExit(result)


# The installed service has its own lifecycle. Never deploy, unpause, change
# grants or restart the machine when asked only to run the current node.
START_NODE = """
import fcntl,os,runpy,subprocess,sys,time
host=runpy.run_path(sys.argv[1])
root=host['ROOT']
host['require'](os.getuid()!=0 and root.resolve()==root and root.stat().st_uid==os.getuid()
                and not root.stat().st_mode&0o077,'Invalid build account')
with (root/'deploy.lock').open('a') as lock:
    fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    host['require'](not host['PENDING'].exists(),'Resolve pending switch first')
    key=host['read_pointer'](host['CURRENT'])
    host['require'](bool(key),'No installed release; use deploy first')
    host['exact'](host['checked'](key))
    host['service']('start')
    for attempt in range(20):
        try:
            host['report'](True)
            break
        except (OSError,subprocess.CalledProcessError):
            if attempt==19:raise
            time.sleep(.25)
"""


def cache(dest):
    # Never sync Cargo or Pub homes wholesale: they can contain credentials.
    cargo=Path.home()/'.cargo/registry'
    pub=CLIENT/'.local/pub-cache'
    crates={}
    for repo in [CLIENT,SERVER]:
        for p in tomllib.loads((repo/'Cargo.lock').read_text())['package']:
            if 'source' not in p:
                continue
            require(p['source']=='registry+https://github.com/rust-lang/crates.io-index','Unexpected source')
            crates[(p['name'],p['version'])]=p['checksum']
    def add(src,target,digest=None):
        require(src.is_file() and not src.is_symlink() and (not digest or sha(src)==digest),f'Cache mismatch: {src.name}')
        target.parent.mkdir(parents=True,exist_ok=True)
        shutil.copyfile(src,target)
    for (name,version),digest in crates.items():
        require(re.fullmatch(r'[\w+-]+',name) and '/' not in version,'Invalid crate name')
        path=Path('cache')/INDEX/(name+'-'+version+'.crate')
        add(cargo/path,dest/'cargo/registry'/path,digest)
        key=name.lower()
        prefix=str(len(key)) if len(key)<3 else '3/'+key[0] if len(key)==3 else key[:2]+'/'+key[2:4]
        path=Path('index')/INDEX/'.cache'/prefix/key
        add(cargo/path,dest/'cargo/registry'/path)
    path=Path('index')/INDEX/'config.json'
    add(cargo/path,dest/'cargo/registry'/path)
    lock=(CLIENT/'apps/desktop/pubspec.lock').read_text()
    count=0
    for name,block in re.findall(r'^  ([\w]+):\n((?:    [^\n]*\n)+)',lock,re.M):
        if 'source: hosted' not in block:
            continue
        require('url: "https://pub.dev"' in block,'Unexpected pub host')
        version=re.search(r'version: "([\w.+-]+)"',block)[1]
        digest=re.search(r'sha256: "?([a-f0-9]{64})',block)[1]
        pkg=f'{name}-{version}'
        pin=Path('hosted-hashes/pub.dev')/(pkg+'.sha256')
        require((pub/pin).read_text().strip()==digest,'Pub hash mismatch '+pkg)
        add(pub/pin,dest/'pub'/pin)
        directory=Path('hosted/pub.dev')/pkg
        for src in (pub/directory).rglob('*'):
            if src.is_file():
                add(src,dest/'pub'/src.relative_to(pub))
        count+=1
    require(count and count==lock.count('source: hosted'),'Incomplete Pub cache')


def tools(folder):
    """Provision an authorized host without copying a developer home."""
    pins=json.loads((RECIPE/'linux-dev-tools.json').read_bytes())
    for name,digest in pins.items():
        if name.startswith('flutter_linux_'):
            url='https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/'+name
        elif name.startswith('protoc-'):
            url='https://repo.maven.apache.org/maven2/com/google/protobuf/protoc/4.36.2/'+name
        elif name=='rustup-init':
            url='https://static.rust-lang.org/rustup/archive/1.29.4/x86_64-unknown-linux-gnu/rustup-init'
        else:
            date='2026-07-16' if '-1.97.1-' in name else '2026-09-03'
            url=f'https://static.rust-lang.org/dist/{date}/'+name
        source=folder/name
        if not source.exists():
            subprocess.run(['curl','--proto','=https','--proto-redir','=https','--retry','2',
                            '--connect-timeout','12','--max-time','1200','-fsSL',url,'-o',source],check=True)
        require(sha(source)==digest,'Tool checksum mismatch: '+name)


def snapshot(root):
    vendor=json.loads((CLIENT/'config/runtime.lock.json').read_text())['vendor_directory']
    require(re.fullmatch('vendor/runtime-[a-f0-9]{7,40}',vendor),'Runtime pin')
    network=json.loads((CLIENT/'config/orange-network.lock.json').read_bytes())
    network_dir=network['vendor_directory']
    require(re.fullmatch('vendor/network-[a-f0-9]{12}',network_dir),'Orange Network pin')
    common=['Cargo.lock','Cargo.toml']
    client=common+[vendor,network_dir,'scripts/network-source.py','crates/desktop-bridge','config','contracts','scripts/import-runtime.py',
        'scripts/model-bundle-fingerprint.py','scripts/model_bundle.py','apps/desktop/lib','apps/desktop/hook',
        'apps/desktop/linux','apps/desktop/assets','apps/desktop/pubspec.lock','apps/desktop/pubspec.yaml']
    server=common+['crates/domain','crates/protocol','crates/model-runtime','crates/platform-files',
        'crates/orange-network','crates/orange-network-protocol',
        'services/worker/Cargo.toml',
        'services/worker/src',
        'contracts/personal-node','contracts/proto','contracts/json-schema','contracts/fixtures',
        'contracts/registry','config/local-*.json','config/transcription-probe.v1.json',
        'backends/orange_inference_backends/*.py','distribution/personal/linux-node.py',
        'distribution/personal/switch-node.py','distribution/personal/nearby-pair.py',
        'distribution/personal/dev-host.py']
    # Record both components at one immutable revision, even if HEAD moves.
    revision=git(TOP,'rev-parse','HEAD').decode().strip()
    facts={'files':{}}
    for repo,role,paths in ((SERVER,'server',server),(CLIENT,'desktop',client)):
        rev=revision
        require(not git(repo,'status','--porcelain','--',*paths),role+' build inputs have uncommitted edits')
        facts[role]=rev
        target=root/role
        target.mkdir()
        # git archive receives explicit source directories, never .local or untracked files.
        with tempfile.TemporaryFile() as f:
            subprocess.run(['git','-C',repo,'archive',rev,'--',*paths],stdout=f,check=True)
            f.seek(0)
            subprocess.run(['tar','xf','-','-C',target],stdin=f,check=True)
        if role=='server':
            proto=Path(os.environ.get('PROTOC_INCLUDE','/opt/homebrew/include'))/'google/protobuf/timestamp.proto'
            require(sha(proto)=='fa6c44dca2c90a2aaf3a1e4776cef2e9177f70fba365f236269f0f41ac166c96','Need Protobuf 36.2 timestamp.proto')
            dest=target/'contracts/proto/google/protobuf/timestamp.proto'
            dest.parent.mkdir(exist_ok=True,parents=True)
            shutil.copyfile(proto,dest)
            # Export only the node's workspace. Metadata prunes unused lock entries;
            # no dependency absent from the committed lock may enter the build.
            cargo=target/'Cargo.toml'
            members=['crates/'+n for n in ('domain','protocol','model-runtime','platform-files','orange-network','orange-network-protocol')]+['services/worker']
            cargo.write_text(re.sub(r'^members = .*$', 'members = '+json.dumps(members),cargo.read_text(),1,re.M))
            lock=target/'Cargo.lock'
            def ids():
                return {(p['name'],p['version'],p.get('source'),p.get('checksum'))
                        for p in tomllib.loads(lock.read_text())['package']}
            allowed=ids()
            subprocess.run(['rustup','run','1.97.1','cargo','metadata','--offline','--format-version','1'],
                           cwd=target,check=True,stdout=subprocess.DEVNULL)
            require(ids()<=allowed,'Node dependencies changed')
        else:
            subprocess.run([sys.executable,'-B',target/'scripts/network-source.py','--server',SERVER],check=True,cwd=target)
            subprocess.run(['rustup','run','1.98.1','cargo','metadata','--locked','--offline','--format-version','1'],
                           cwd=target,check=True,stdout=subprocess.DEVNULL)
        for p in sorted(target.rglob('*')):
            require(not p.is_symlink(),'Unexpected source link')
            if not p.is_file():
                continue
            rel=p.relative_to(root)
            require(not set(rel.parts).intersection({'.env','.local','.git','target','build','node_modules'})
                    and p.suffix not in ('.gguf','.key','.pem','.p12','.sqlite'),f'Unexpected payload {rel}')
            facts['files'][rel.as_posix()]=sha(p)
    require(git(TOP,'rev-parse','HEAD').decode().strip()==revision, 'Checkout changed during export')
    facts['version']=version(root/'desktop')
    data=json.dumps(facts,sort_keys=True,indent=2).encode()
    (root/'inputs.json').write_bytes(data)
    return hashlib.sha256(data).hexdigest(),facts


def main():
    os.umask(0o077)
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('action',choices=['run','project','bootstrap','prepare','build','deploy','status','rollback','verify','desktop','node'])
    cli.add_argument('machine',nargs='?',choices=['macos','ubuntu'])
    cli.add_argument('--host',default=os.getenv('ORANGE_UBUNTU',''))
    cli.add_argument('--socket',type=Path,default=os.environ.get('ORANGE_SSH_SOCKET'))
    cli.add_argument('--stage-only',action='store_true',help='Check local inputs without launching or contacting Ubuntu')
    cli.add_argument('--root',type=Path,help='Trusted workspace for the local project tool')
    cli.add_argument('--coder',action='store_true',help='Enable the pinned local 0.5B coding model for this pairing')
    a=cli.parse_args()
    if a.action=='project':
        if a.machine!='macos':
            cli.error('Use ./dev project macos --root <trusted project>')
        return project_tool(a.root,a.coder,a.stage_only)
    if a.root is not None or a.coder:
        cli.error('--root and --coder only apply to project macos')
    if a.action=='status' and a.machine is None:
        print(json.dumps(local_status(),indent=2))
        return
    if a.action in ('run','build') and a.machine=='macos':
        return macos(a.action,a.stage_only)
    if a.machine!='ubuntu':
        cli.error('Use ./dev status, ./dev run macos, ./dev build macos or ./dev <action> ubuntu')
    if not a.stage_only:
        require(re.fullmatch(r'[a-z_][a-z0-9_-]*@[a-zA-Z0-9][a-zA-Z0-9.-]*',a.host),'Expected user@host')
    with tempfile.TemporaryDirectory(prefix='orange-dev-') as name:
        temp=Path(name)
        payload=temp/'inputs'
        payload.mkdir()
        if a.action in ('build','deploy','desktop','node'):
            key,manifest=snapshot(payload)
            print('Release',manifest['version'],key[:16],len(manifest['files']),'files',flush=True)
        else:
            key='-'
        if a.action=='bootstrap':
            archive=temp/'dist'
            archive.mkdir()
            tools(archive)
            for script in ('linux-tools.py','linux-dev-tools.json'):
                require((RECIPE/script).read_bytes()==git(SERVER,'show','HEAD:./distribution/personal/'+script),'Uncommitted toolchain recipe')
                shutil.copyfile(RECIPE/script,payload/script)
        if a.action=='prepare':
            cache(payload)
            print('Locked dependency cache ready',flush=True)
        if a.stage_only:
            return
        sock=a.socket or temp/'ssh'
        require(sock.is_absolute() and not re.search(r'\s',str(sock)),'Invalid SSH control path')
        ssh=['ssh','-F','/dev/null','-S',str(sock),'-o','StrictHostKeyChecking=yes','-o','ForwardAgent=no','-o','ConnectTimeout=10']
        if a.socket:
            require(sock.is_socket() and sock.stat().st_uid==os.getuid(),'Expected private SSH control socket')
        else:
            subprocess.run([*ssh,'-M','-fN',a.host],check=True)
        ssh+=['-o','BatchMode=yes']
        def remote(command):
            subprocess.run([*ssh,a.host,'set -eu; umask 077; '+command],check=True)
        def transfer(folder,sub):
            subprocess.run(['rsync','-rtc','--partial','-e',shlex.join(ssh),str(folder)+'/',a.host+':'+REMOTE+'/'+sub+'/'],check=True)
        try:
            subprocess.run([*ssh,'-O','check',a.host],check=True)
            remote(f'base="$HOME/{REMOTE}"; mkdir -p "$base"; test "$(realpath "$base")" = "$base"; '
                   'test "$(stat -c %u:%a "$base")" = "$(id -u):700"; cd "$base"; '
                   'for dir in incoming cache; do test ! -L "$dir";mkdir -p "$dir";done')
            if a.action=='bootstrap':
                remote(f'cd {REMOTE}; test ! -L dist; mkdir -p dist')
                transfer(archive,'dist')
                transfer(payload,'incoming')
                remote(f'cd {REMOTE}; python3 -IBu incoming/linux-tools.py')
                return
            if a.action=='prepare':
                transfer(payload,'cache')
                return
            if key!='-':
                transfer(payload,'incoming')
            # The remote program is the one from the audited server revision.
            runner='server/distribution/personal/dev-host.py'
            if key!='-':
                expected=manifest['files'][runner]
            else:
                expected=hashlib.sha256(git(SERVER,'show','HEAD:./distribution/personal/dev-host.py')).hexdigest()
            path='incoming/'+runner
            launch=(shlex.join(['python3','-IBu','-c',START_NODE,path]) if a.action=='run'
                    else f'python3 -IBu {path} {a.action} {key}')
            remote(f'cd {REMOTE}; echo "{expected}  {path}" | sha256sum --quiet -c -; {launch}')
        finally:
            if not a.socket:
                subprocess.run([*ssh,'-O','exit',a.host])


if __name__=='__main__':
    main()
