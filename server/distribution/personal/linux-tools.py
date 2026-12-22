"""Install the pinned user toolchains from an offline dist/ directory."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path.home()/'.local/share/orange-agent-dev'
TOOLS = ROOT/'tools'
def run(*args, **opts):
    subprocess.run(args, check=True, **opts)

def install():
    os.umask(0o077)
    if os.getuid()==0 or ROOT.resolve()!=ROOT or ROOT.stat().st_uid!=os.getuid() or ROOT.stat().st_mode&0o077:
        raise ValueError("Expected a private user deployment root")
    pins=json.loads(Path(__file__).with_name('linux-dev-tools.json').read_bytes())
    for name,sha in pins.items():
        src=ROOT/'dist'/name
        with src.open('rb') as f:
            if src.is_symlink() or hashlib.file_digest(f,'sha256').hexdigest()!=sha:
                raise ValueError(name)
    TOOLS.mkdir(exist_ok=True)
    for version in ('1.97.1','1.98.1'):
        prefix=TOOLS/('rust-'+version)
        if not prefix.exists():
            with tempfile.TemporaryDirectory(dir=TOOLS) as tmp:
                dest=Path(tmp)/'rust'
                for package in ('rustc','cargo','rust-std'):
                    name,=[n for n in pins if n.startswith(f'{package}-{version}-')]
                    run('tar','xf',ROOT/'dist'/name,'-C',tmp)
                    run('bash',Path(tmp)/name.split('.tar.')[0]/'install.sh','--disable-ldconfig',
                        '--prefix='+str(dest),stdout=subprocess.DEVNULL)
                dest.rename(prefix)
        run(prefix/'bin/rustc','--version')
    binary=TOOLS/'protoc'
    if not binary.exists():
        shutil.copyfile(ROOT/'dist/protoc-4.36.2-linux-x86_64.exe',binary)
        binary.chmod(0o700)
    run(binary,'--version')
    sdk=TOOLS/'flutter'
    if not sdk.exists():
        with tempfile.TemporaryDirectory(dir=TOOLS) as tmp:
            run('tar','xf',ROOT/'dist/flutter_linux_3.47.9-stable.tar.xz','-C',tmp)
            (Path(tmp)/'flutter').rename(sdk)
    commit=subprocess.check_output(['git','-C',sdk,'rev-parse','HEAD'],text=True).strip()
    if commit!='c197ca5199e9ee5661e865596c9c07294dfab51c':
        raise ValueError('Flutter revision mismatch')
    setup=dict(os.environ,FLUTTER_SUPPRESS_ANALYTICS='true',DART_SUPPRESS_ANALYTICS='true',
               PUB_CACHE=str(ROOT/'cache/pub'),FLUTTER_ROOT=str(sdk),XDG_CONFIG_HOME=str(ROOT/'cache/config'))
    dart=sdk/'bin/cache/dart-sdk/bin/dart'
    if (sdk/'.pub-preload-cache').is_dir():
        run(dart,'pub','cache','preload',*sorted((sdk/'.pub-preload-cache').glob('*.tar.gz')),env=setup,stdout=subprocess.DEVNULL)
    run(dart,'pub','--suppress-analytics','get','--offline',cwd=sdk/'packages/flutter_tools',env=setup,stdout=subprocess.DEVNULL)
    run(dart,'--version',env=setup)
    rustup=TOOLS/'rustup'
    if not rustup.exists():
        shutil.copyfile(ROOT/'dist/rustup-init',rustup)
        rustup.chmod(0o700)
    if hashlib.sha256(rustup.read_bytes()).hexdigest()!=pins['rustup-init']:
        raise ValueError('Rustup digest mismatch')
    toolchains=TOOLS/'rustup-home/toolchains'
    toolchains.mkdir(exist_ok=True,parents=True)
    link=toolchains/'1.98.1-x86_64-unknown-linux-gnu'
    if not link.exists():
        link.symlink_to(TOOLS/'rust-1.98.1')
    if link.resolve()!=TOOLS/'rust-1.98.1':
        raise ValueError('Unexpected toolchain')
    run(rustup,'run','1.98.1','cargo','-V',env=dict(setup,RUSTUP_HOME=str(toolchains.parent)))
    print('PASS locked Linux toolchains')

if __name__=='__main__':
    install()
