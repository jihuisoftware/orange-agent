"""Build the macOS personal CPU node twice from one local commit, without network access."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile
import tempfile

ROOT=Path(__file__).resolve().parents[1]
TARGET='aarch64-apple-darwin'
RUST='1.97.1'
BINARY='orange-personal-node'


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()


def output(*args):
    return subprocess.check_output(args,cwd=ROOT,text=True).strip()


def build(source, vendor, dest, toolchain, protoc):
    with tempfile.TemporaryDirectory(prefix='oa-mac-node-',dir='/private/tmp') as private:
        work=Path(private)
        project=work/'src'
        project.mkdir()
        with tempfile.TemporaryFile(dir=work) as data:
            subprocess.run(['git','archive',source,'Cargo.toml','Cargo.lock','rust-toolchain.toml',
                            'contracts','crates','config','backends','services/worker','services/control-plane/Cargo.toml',
                            'services/control-plane/src'],cwd=ROOT,stdout=data,check=True)
            data.seek(0)
            with tarfile.open(fileobj=data) as archive:
                archive.extractall(project,filter='data')
        cargo=work/'cargo'
        cargo.mkdir()
        (cargo/'config.toml').write_text(
            '[source.crates-io]\nreplace-with="locked"\n[source.locked]\ndirectory='+json.dumps(str(vendor))+'\n')
        target=work/'target'
        env=dict(HOME=str(work),PATH=f'{toolchain}:/opt/homebrew/bin:/usr/bin:/bin',
                 CARGO_HOME=str(cargo),CARGO_NET_OFFLINE='true',CARGO_INCREMENTAL='0',
                 CARGO_TARGET_DIR=str(target),PROTOC=protoc,
                 SOURCE_DATE_EPOCH=output('git','show','-s','--format=%ct',source),
                 CARGO_ENCODED_RUSTFLAGS='\x1f'.join([
                    f'--remap-path-prefix={work}=/orange-build',
                    f'--remap-path-prefix={vendor}=/orange-vendor',
                    f'--remap-path-prefix={toolchain.parent}=/orange-rust',
                 ]))
        subprocess.run([toolchain/'cargo','build','--release','--frozen','--jobs','2',
                        '--package','orange-worker','--bin',BINARY],cwd=project,env=env,check=True,timeout=2400)
        built=target/'release'/BINARY
        subprocess.run(['codesign','--verify','--strict',built],check=True)
        if output('xcrun','lipo','-archs',built)!='arm64':
            raise ValueError('wrong architecture')
        if str(work).encode() in built.read_bytes():
            raise ValueError('temporary path in release')
        shutil.copyfile(built,dest)
        dest.chmod(0o700)


def main():
    os.umask(0o077)
    p=argparse.ArgumentParser()
    p.add_argument('--source',required=True)
    p.add_argument('--vendor',type=Path,required=True)
    p.add_argument('--out',type=Path,required=True)
    opts=p.parse_args()
    if platform.system()!='Darwin' or platform.machine()!='arm64':
        p.error('macOS arm64 is required')
    if len(opts.source)!=40 or not all(c in '0123456789abcdef' for c in opts.source):
        p.error('full local source hash required')
    source=output('git','rev-parse',opts.source+'^{commit}')
    vendor=opts.vendor.resolve(strict=True)
    lock=hashlib.sha256(subprocess.check_output(['git','show',source+':Cargo.lock'],cwd=ROOT)).hexdigest()
    if vendor.name!='vendor-'+lock:
        p.error('use the versioned vendor tree for this Cargo.lock')
    toolchain=Path(output('rustup','which','--toolchain',RUST,'cargo')).parent
    if not output(toolchain/'rustc','--version').startswith('rustc '+RUST+' '):
        p.error('wrong compiler')
    protoc=shutil.which('protoc')
    if not protoc or output(protoc,'--version')!='libprotoc 36.2':
        p.error('protoc 36.2 required')
    opts.out.mkdir(mode=0o700,parents=True,exist_ok=False)
    for n in (1,2):
        dest=opts.out/f'node-{n}'
        build(source,vendor,dest,toolchain,protoc)
        print('verified build',n,digest(dest),flush=True)
    first=opts.out/'node-1'
    second=opts.out/'node-2'
    if digest(first)!=digest(second):
        raise ValueError('clean builds differ')
    (opts.out/'receipt.json').write_text(json.dumps(dict(source=source,lock=lock,target=TARGET,
        rust=RUST,protoc='36.2',sha256=digest(first),clean_builds=2),indent=2)+'\n')


if __name__=='__main__':
    main()
