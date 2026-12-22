"""Local owner fixture only. Run a Mac-validated before/after pair in disposable pinned guests."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import stat
import subprocess

LAYER=runpy.run_path(str(Path(__file__).resolve().parents[1]/'distribution/personal/rust-vm/cargo_layer.py'))
record=LAYER['record']
sha=LAYER['base']['sha']
ENTRY=['Cargo.toml','Cargo.lock']+[f'crates/{member}/{name}' for member in ('labels','review')
                                  for name in ('Cargo.toml','src/lib.rs','tests/rules.rs')]


def run(vm,layer,files):
    if vm.is_symlink() or vm.stat().st_uid!=os.getuid() or vm.stat().st_mode & 0o077:
        raise ValueError('untrusted profile directory')
    manifest=vm/'profile.json'
    if sha(manifest)!=LAYER['base']['PIN'] or manifest.is_symlink():raise ValueError('unexpected VM policy')
    assets=json.loads(manifest.read_bytes())
    if set(assets)|{'profile.json'}!={p.name for p in vm.iterdir()}:raise ValueError('unrecognized VM asset')
    for name,digest in assets.items():
        f=vm/name
        if not f.is_file() or f.is_symlink() or f.stat().st_uid!=os.getuid() or sha(f)!=digest:
            raise ValueError('profile mismatch')
    with os.fdopen(os.memfd_create('oa-frozen'), 'w+b') as image:
        for payload in ((vm/'base.gz').read_bytes(),layer):
            image.write(payload)
            image.write(b'\0'*(-image.tell()%4))
        for folder in sorted({str(parent) for name in ENTRY for parent in Path('project',name).parents if parent!=Path('.')}):
            record(image,folder,stat.S_IFDIR|0o555)
        for name in ENTRY:record(image,'project/'+name,stat.S_IFREG|0o444,files[name])
        record(image,'TRAILER!!!',0)
        image.seek(0)
        fd=image.fileno()
        proc=subprocess.run([vm/'qemu','-no-user-config','-nodefaults','-display','none','-serial','stdio',
                '-monitor','none','-no-reboot','-machine','pc,accel=kvm','-cpu','host','-m','3072M','-smp','1','-nic','none',
                '-sandbox','on,obsolete=deny,elevateprivileges=deny,spawn=deny,resourcecontrol=deny','-bios','bios',
                '-L','.','-kernel','kernel','-initrd',f'/proc/self/fd/{fd}',
                '-append','console=ttyS0,115200 quiet loglevel=1 rootfstype=ramfs panic=-1 rdinit=/cargo-init'],
                pass_fds=[fd],timeout=45,cwd=vm,env={'LD_LIBRARY_PATH':str(vm)},stdin=subprocess.DEVNULL,
                capture_output=True,check=True)
        if len(proc.stdout)>266240:raise ValueError('oversize guest reply')
        response,=[row for row in proc.stdout.splitlines() if row.startswith(b'OA_CARGO_2 ')]
        _,c,t,encoded,end=response.split()
        assert end==b'END'
        return int(c),int(t),bytes.fromhex(encoded.decode()).decode()


def main():
    parser=argparse.ArgumentParser()
    for name in ('dir','sample','archives'):parser.add_argument('--'+name,type=Path,required=True)
    opt=parser.parse_args()
    root=opt.dir.resolve(strict=True)
    if os.getuid()==0 or root.stat().st_uid!=os.getuid() or root.stat().st_mode&0o077:raise ValueError('owner directory')
    vm=root/'vm'
    layer=LAYER['payload'](root,root/(LAYER['CARGO']+'.tar.xz'),opt.archives)
    assert layer==LAYER['payload'](root,root/(LAYER['CARGO']+'.tar.xz'),opt.archives)
    assert hashlib.sha256(layer).hexdigest()==LAYER['LAYER_HASH']
    print('CARGO_LAYER',hashlib.sha256(layer).hexdigest(),flush=True)
    def read(p):
        if not p.is_file() or p.is_symlink() or p.stat().st_size>65536:raise ValueError('invalid fixture')
        return p.read_bytes()
    files={name:read(opt.sample/name) for name in ENTRY}
    def snapshot(entries):
        return hashlib.sha256(b''.join(n.encode()+b'\0'+hashlib.sha256(entries[n]).digest() for n in sorted(entries))).hexdigest()
    print('SNAPSHOT original',snapshot(files),flush=True)
    for label in ['original','fixed','stale','checksum']:
        if label=='fixed':
            for name in ('labels','review'):
                files['crates/'+name+'/src/lib.rs']=read(root/(name+'.rs'))
            print('SNAPSHOT fixed',snapshot(files),flush=True)
        data=dict(files)
        if label=='stale':data['Cargo.toml']=files['Cargo.toml'].replace(b'1.0.18',b'1.0.17')
        if label=='checksum':data['Cargo.lock']=files['Cargo.lock'].replace(LAYER['ARCHIVES']['itoa-1.0.18'].encode(),b'0'*64)
        c,t,log=run(vm,layer,data)
        scores=re.findall(r'^test result: (?:ok|FAILED)\. (\d+) passed; (\d+) failed; 0 ignored;',log,re.MULTILINE)
        passed=sum(int(x) for x,_ in scores)
        failed=sum(int(x) for _,x in scores)
        print('CARGO_GUEST',label,'compile',c,'tests',t,'passed',passed,'failed',failed,flush=True)
        if label in ('original','fixed'):
            assert c==0 and len(scores)==4 and (t,passed,failed)==((101,2,2) if label=='original' else (0,4,0)), log[:900]
        else:
            assert c!=0 and t==-1 and len(scores)==0 and 'itoa' in log, log[:900]
    print('CARGO_GUEST_OK offline=true networkDevices=0 mounts=0')

if __name__=='__main__':
    os.umask(0o077)
    if not __debug__:raise ValueError('requires assertions')
    main()
