"""Optional, owner-initiated Ubuntu and Rust downloads. Never used during execution."""
import argparse
import json
import os
from pathlib import Path
import stat
import subprocess
import runpy
DIR=Path(__file__).resolve().parent
sha=runpy.run_path(str(DIR/"build.py"))["sha"]

UBUNTU="""liba/libaio/libaio1t64_0.3.113-6build1.1_amd64.deb
n/ndctl/libdaxctl1_77-2ubuntu2_amd64.deb
n/ndctl/libndctl6_77-2ubuntu2_amd64.deb
p/pmdk/libpmem1_1.13.1-1.1ubuntu2_amd64.deb
libu/liburing/liburing2_2.5-1build1_amd64.deb
d/device-tree-compiler/libfdt1_1.7.0-2build1_amd64.deb
q/qemu/qemu-system-x86_8.2.2+ds-0ubuntu1.20_amd64.deb
q/qemu/qemu-system-data_8.2.2+ds-0ubuntu1.20_all.deb
l/linux-signed-hwe-7.0/linux-image-7.0.0-44-generic_7.0.0-44.44~24.04.1_amd64.deb
s/seabios/seabios_1.16.3-2_all.deb"""


def regular(path):
    m=path.lstat()
    return stat.S_ISREG(m.st_mode) and m.st_nlink==1 and m.st_uid==os.getuid()


def fetch(folder,offline,cargo=False):
    os.umask(0o077)
    if not offline:folder.mkdir(mode=0o700,exist_ok=True)
    if (os.geteuid()==0 or folder.absolute()!=folder.resolve() or not folder.is_dir() or
        folder.stat().st_uid!=os.getuid() or folder.stat().st_mode & 0o077):
        raise ValueError('use a private owner directory')
    lock=json.loads((DIR/'inputs.json').read_bytes())
    if cargo:
        layer=runpy.run_path(str(DIR/'cargo_layer.py'))
        lock[layer['CARGO']+'.tar.xz']=layer['CARGO_HASH']
    urls={Path(s).name.split('_')[0]+'.deb':'https://archive.ubuntu.com/ubuntu/pool/main/'+s for s in UBUNTU.splitlines()}
    for name in lock:
        if name.endswith('.tar.xz') and Path(name).name==name:
            urls[name]='https://static.rust-lang.org/dist/2026-07-16/'+name
    if set(urls)!=set(lock):raise ValueError('unexpected input list')
    for name,url in sorted(urls.items()):
        dst=folder/name
        if not offline and not os.path.lexists(dst):
            part=folder/(name+'.partial')
            if os.path.lexists(part) and not regular(part):raise ValueError('unsafe partial download')
            subprocess.run(['/usr/bin/curl','-q','--fail','--silent','--show-error','--proto','=https',
                            '--connect-timeout','12','--max-time','600','--retry','1','--continue-at','-',
                            '--output',str(part),url],check=True,timeout=1240)
            if not regular(part) or sha(part)!=lock[name]:raise ValueError('checksum mismatch for '+name)
            part.replace(dst)
        if not regular(dst) or sha(dst)!=lock[name]:raise ValueError('invalid '+name)
    print('Verified',len(lock),'locked inputs')


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('deps',type=Path)
    parser.add_argument('--offline',action='store_true')
    parser.add_argument("--cargo",action="store_true")
    args=parser.parse_args()
    fetch(args.deps,args.offline,args.cargo)
