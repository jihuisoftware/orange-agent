"""Assemble a private, offline Ubuntu x86_64 host profile. No system installation."""
import argparse,gzip,hashlib,json,os,platform,shutil,stat,subprocess,tarfile,tempfile
from pathlib import Path

RUST='rustc-1.97.1-x86_64-unknown-linux-gnu'
STD='rust-std-1.97.1-x86_64-unknown-linux-musl'
PIN='489351039a52cb764b2735d63c00de8f708eb011f638500f51c30fba319770c3'
DIR=Path(__file__).resolve().parent

def sha(file):
    with file.open('rb') as src:
        return hashlib.file_digest(src,'sha256').hexdigest()

def member(out,name,mode,body=b'',uid=0,device=0):
    raw=name.encode()+b'\0'
    header=(out.tell()+1,mode,uid,uid,1,0,len(body),0,0,1 if device else 0,device,len(raw),0)
    out.write(b'070701'+''.join('%08x'%n for n in header).encode()+raw)
    out.write(b'\0'*(-out.tell()%4))
    out.write(body)
    out.write(b'\0'*(-out.tell()%4))

def image(dest,guest):
    with dest.open('xb') as raw,gzip.GzipFile(filename='',mode='wb',compresslevel=2,fileobj=raw,mtime=0) as out:
        for d in ['proc','dev','src','work']:
            member(out,d,stat.S_IFDIR|0o755,uid=1000 if d=='work' else 0)
        for name,n in [('null',3),('zero',5),('random',8),('urandom',9)]:
            member(out,'dev/'+name,stat.S_IFCHR|0o666,device=n)
        for file in sorted(guest.rglob('*')):
            name=file.relative_to(guest).as_posix()
            if file.is_dir():
                member(out,name,stat.S_IFDIR|0o755)
            else:
                member(out,name,stat.S_IFREG|0o555,file.read_bytes())
        member(out,'TRAILER!!!',0)

def build(deps,dest,tmp):
    lock=json.loads((DIR/'inputs.json').read_bytes())
    for name,digest in lock.items():
        if not (deps/name).is_file() or sha(deps/name)!=digest:raise ValueError('Verify locked input '+name)
    tools=tmp/'tools'
    guest=tmp/'guest'
    guest.mkdir()
    for name in sorted(lock):
        if name.endswith('.deb'):
            subprocess.run(['/usr/bin/dpkg-deb','-x',deps/name,tools],check=True)
    for src,part in ((RUST,'rustc'),(STD,'rust-std-x86_64-unknown-linux-musl')):
        with tarfile.open(deps/(src+'.tar.xz')) as arc:
            arc.extractall(tmp,filter='data')
        sub=tmp/src/part
        lib=guest/'rust/lib'
        lib.mkdir(parents=True,exist_ok=True)
        if part=='rustc':
            (guest/'rust/bin').mkdir()
            for p in [sub/'bin/rustc',sub/'lib/rustlib/x86_64-unknown-linux-gnu/bin/rust-lld']:
                shutil.copyfile(p,guest/'rust/bin'/p.name)
            for p in (sub/'lib').glob('*.so*'):
                shutil.copyfile(p,lib/p.name)
        else:
            shutil.copytree(sub/'lib/rustlib/x86_64-unknown-linux-musl',lib/'rustlib/x86_64-unknown-linux-musl')
    for name,digest in json.loads((DIR/'guest-libs.json').read_bytes()).items():
        if name!=Path(name).name or sha(Path('/lib/x86_64-linux-gnu')/name)!=digest:
            raise ValueError('guest library changed: '+name)
        path='lib64' if name.startswith('ld-') else 'lib'
        (guest/path).mkdir(exist_ok=True)
        shutil.copyfile('/lib/x86_64-linux-gnu/'+name,guest/path/name)
    subprocess.run(['/usr/bin/gcc','-static','-Wall','-Wextra','-Werror','-O2','-s','-o',guest/'init',DIR/'init.c'],check=True)
    dest.mkdir(mode=0o700)
    for source,name in [('boot/vmlinuz-7.0.0-44-generic','kernel'),('usr/bin/qemu-system-x86_64','qemu'),
                        ('usr/share/seabios/bios-256k.bin','bios'),('usr/share/qemu/kvmvapic.bin','kvmvapic.bin'),
                        ('usr/share/qemu/linuxboot_dma.bin','linuxboot_dma.bin'),('usr/share/qemu/linuxboot.bin','linuxboot.bin')]:
        shutil.copyfile(tools/source,dest/name)
    (dest/'qemu').chmod(0o500)
    for lib in (tools/'usr/lib/x86_64-linux-gnu').glob('lib*.so*'):
        if lib.is_file():shutil.copyfile(lib,dest/lib.name)
    image(dest/'base.gz',guest)
    index={p.name:sha(p) for p in sorted(dest.iterdir())}
    record=dest/'profile.json'
    record.write_text(json.dumps(index,sort_keys=True,indent=2)+'\n')
    if sha(record)!=PIN:raise ValueError('unverified profile; do not launch')
    print('rust-vm-v1',sha(record))

if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('deps',type=Path)
    parser.add_argument('dest',type=Path)
    args=parser.parse_args()
    if platform.system()!='Linux' or platform.machine()!='x86_64' or os.geteuid()==0:
        raise SystemExit('Requires a non-root Linux x86_64 owner')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir=args.dest.absolute().parent) as folder:
        staged=Path(folder)/'profile'
        if os.path.lexists(args.dest):raise ValueError('new destination required')
        build(args.deps,staged,Path(folder))
        staged.rename(args.dest)
