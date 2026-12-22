#!/usr/bin/env python3.12
"""Two independent offline CLI builds from the pinned personal desktop commit."""
import argparse
import gzip
import hashlib
import io
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import tomllib

ROOT=Path(__file__).resolve().parents[1]
NODE='d1e9d50a77e5d570c925adb03afa8a7e9b8c58cf14dff947f6839f35bd757558'
BACKEND='d65c8c8f6ceafff9ba11130ba53e6572e1e0f8f2cc03b3aac6851776f4665a23'
MANIFEST='distribution/project-runner/Cargo.toml'


def sha(data):
    return hashlib.sha256(data).hexdigest()


def git(*args):
    return subprocess.check_output(['git','-C',ROOT,*args])


def build(tree,epoch):
    # Cargo includes the absolute source IDs of out-of-tree path dependencies
    # in crate hashes before rustc sees --remap-path-prefix. Keep the vendored
    # runtime inside the release workspace root, with its own workspace intact.
    manifest=tree/MANIFEST
    source=manifest.read_text()
    assert source.count('"../../')==3 and source.count('[workspace]')==1
    (tree/'Cargo.toml').write_text(source.replace('"../../','"').replace(
        '[workspace]','[workspace]\nexclude = ["vendor"]'))
    shutil.copyfile(manifest.with_name('Cargo.lock'),tree/'Cargo.lock')
    rustup=shutil.which('rustup') or '/opt/homebrew/opt/rustup/bin/rustup'
    cargo=Path(subprocess.check_output([rustup,'which','--toolchain','1.98.1','cargo'],text=True).strip())
    env=dict(os.environ,PATH=str(cargo.parent)+':'+os.environ['PATH'],CARGO_NET_OFFLINE='true',
             CARGO_TARGET_DIR=str(tree/'target'),CARGO_BUILD_JOBS='2',CARGO_INCREMENTAL='0',SOURCE_DATE_EPOCH=epoch,
             RUSTFLAGS=f'--remap-path-prefix={tree}=/orange-project',CFLAGS=f'-ffile-prefix-map={tree}=/orange-project',
             CXXFLAGS=f'-ffile-prefix-map={tree}=/orange-project',ZERO_AR_DATE='1',TZ='UTC')
    subprocess.run([cargo,'build','--manifest-path','Cargo.toml','--locked','--offline','--release',
                    '--target','aarch64-apple-darwin'],env=env,cwd=tree,check=True,timeout=1200)
    exe=tree/'target/aarch64-apple-darwin/release/orange-project'
    subprocess.run(['codesign','--verify','--strict',exe],check=True)
    libs=subprocess.check_output(['otool','-L',exe],text=True).splitlines()[1:]
    assert libs and all(s.strip().startswith(('/usr/lib/','/System/Library/')) for s in libs)
    return exe.read_bytes()


def cached_notice(dep,files):
    # New parser and archive dependencies are independent of the pinned node.
    label=dep['name']+'-'+dep['version']
    cache=Path(os.environ.get('CARGO_HOME',Path.home()/'.cargo'))/'registry/cache'
    path,=cache.glob('index.crates.io-*/'+label+'.crate')
    data=path.read_bytes()
    assert sha(data)==dep['checksum']
    selected=[]
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        meta=tomllib.loads(archive.extractfile(label+'/Cargo.toml').read().decode())['package']
        assert meta['name']==dep['name'] and meta['version']==dep['version']
        for member in archive:
            parts=Path(member.name).parts
            assert parts[0]==label and '..' not in parts
            if member.isfile() and (parts[-1].upper().startswith(('LICENSE','LICENCE','NOTICE','COPYING')) or
                                   (len(parts)>2 and parts[1].lower()=='licenses')):
                target='licenses/cargo/'+member.name
                files[target]=archive.extractfile(member).read()
                selected.append(target)
    assert selected, label+' license not found'
    return dict(name=dep['name'],version=dep['version'],registry_checksum=dep['checksum'],
                declared_license=meta.get('license'),notice_files=sorted(selected),additional_upstream_source=None)


def payload(rev,node,program,packaging=None):
    def blob(path):return git('show',rev+':./'+path)
    files={'orange-project':program,'Orange-Project.command':git('show',(packaging or rev)+':./scripts/Orange-Project.command'),
           'README.md':blob('docs/project-agent.md'),'Cargo.lock':blob('distribution/project-runner/Cargo.lock')}
    for src,dest in [('examples/project-application','application'),('examples/project-workspace','workspace'),('examples/project-create','create'),('examples/project-compile','compile'),('examples/project-coding','coding'),('examples/project-checks','examples')]:
        for name in git('ls-tree','-r','--name-only',rev,'--',src).decode().splitlines():
            files[dest+name[len(src):]]=blob(name)
    example=tomllib.loads(files['workspace/Cargo.lock'].decode())
    dependency,=[p for p in example['package'] if 'source' in p]
    assert (dependency['name'],dependency['version'])==('itoa','1.0.18')
    pins=json.loads(blob('config/cargo-offline.json'))
    assert pins['itoa-1.0.18']==dependency['checksum']
    files['archives/approved.json']=blob('config/cargo-offline.json')
    cache=Path(os.environ.get('CARGO_HOME',Path.home()/'.cargo'))/'registry/cache'
    supplied=[]
    for label,checksum in sorted(pins.items()):
        assert re.fullmatch(r'[A-Za-z0-9_-]+-\d+\.\d+\.\d+',label)
        name=label+'.crate'
        crate,=cache.glob('index.crates.io-*/'+name)
        files['archives/'+name]=crate.read_bytes()
        assert sha(files['archives/'+name])==checksum
        package,version=label.rsplit('-',1)
        supplied.append(cached_notice(dict(name=package,version=version,checksum=checksum),files))
    files['archives/notices.json']=(json.dumps(supplied,indent=2,sort_keys=True)+'\n').encode()
    assert sha(node.read_bytes())==NODE
    with tarfile.open(node) as archive:
        def read(name):
            assert '..' not in Path(name).parts and not Path(name).is_absolute()
            entry=archive.getmember('orange-platform/'+name)
            assert entry.isfile()
            return archive.extractfile(entry).read()
        files['bin/llama-server']=read('bin/llama-server')
        assert sha(files['bin/llama-server'])==BACKEND
        for m in archive:
            if m.isfile() and m.name.startswith('orange-platform/licenses/llama.cpp/'):
                name=m.name.removeprefix('orange-platform/')
                files[name]=read(name)
        inventory=json.loads(read('licenses/inventory.json'))
        packages={(p['name'],p['version'],p['registry_checksum']):p for p in inventory['packages']}
        rows=[]
        for dep in tomllib.loads(files['Cargo.lock'].decode())['package']:
            if 'source' not in dep:continue
            assert dep['source'].startswith('registry+')
            key=dep['name'],dep['version'],dep['checksum']
            if key not in packages:
                rows.append(cached_notice(dep,files))
                continue
            row=packages[key]
            assert row['notice_files']
            for name in row['notice_files']:
                assert name.startswith('licenses/')
                files[name]=read(name)
            rows.append(row)
        assert any(p['name']=='itoa' and p['registry_checksum']==dependency['checksum'] for p in rows)
        files['licenses/inventory.json']=json.dumps({'source':rev,'packages':rows},indent=2,sort_keys=True).encode()
    def hashes(names):
        return ''.join(sha(files[n])+'  '+n+'\n' for n in sorted(names)).encode()
    files['PROGRAMS.sha256']=hashes(['orange-project','bin/llama-server',*[p for p in files if p.startswith('archives/')]])
    files['SHA256SUMS']=hashes(files)
    return files,len(rows)


def write(output,files):
    with output.open('xb') as raw,gzip.GzipFile(filename='',mode='wb',fileobj=raw,mtime=0) as zipped,tarfile.open(mode='w',fileobj=zipped) as tar:
        for name,data in sorted(files.items()):
            info=tarfile.TarInfo('Orange-Project/'+name)
            info.size=len(data)
            info.mode=0o755 if name in ('orange-project','bin/llama-server','Orange-Project.command') else 0o644
            tar.addfile(info,io.BytesIO(data))


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--node-package',required=True,type=Path)
    parser.add_argument('--out',required=True,type=Path)
    parser.add_argument('--source',help='Full source commit when only this packaging recipe or the Finder launcher changed')
    args=parser.parse_args()
    if not __debug__ or git('status','--porcelain','--','.'):raise RuntimeError('Clean source and assertions required')
    os.umask(0o077)
    packaging=git('rev-parse','HEAD').decode().strip()
    rev=args.source if args.source is not None else packaging
    assert re.fullmatch('[0-9a-f]{40}',rev)
    assert git('merge-base',rev,packaging).decode().strip()==rev
    assert set(git('diff','--relative','--no-renames','--name-only',rev,packaging,'--','.').splitlines()) <= {b'scripts/package-project-runner.py',b'scripts/Orange-Project.command'}
    epoch=git('show','-s','--format=%ct',rev).decode().strip()
    runtime=json.loads(git('show',rev+':./config/runtime.lock.json'))['vendor_directory']
    subprocess.run(['python3.12','-B',ROOT/'scripts/import-runtime.py','--verify'],check=True,cwd=ROOT)
    args.out.mkdir(parents=True,exist_ok=True,mode=0o700)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-runner-build-') as folder:
        temp=Path(folder)
        for i in (1,2):
            if shutil.disk_usage(temp).free<6*1024**3:raise RuntimeError('Disk space low')
            tree=temp/str(i)
            tree.mkdir()
            raw=git('archive',rev,'--',runtime,'distribution/project-runner','crates/desktop-bridge/examples/orange-project','crates/desktop-bridge/src/host/project_wire.rs','crates/desktop-bridge/src/host/project_schema.rs','crates/desktop-bridge/src/host/cargo_layout.rs','crates/desktop-bridge/src/host/project_scope.rs')
            with tarfile.open(fileobj=io.BytesIO(raw)) as source:
                assert all(f.isfile() or f.isdir() for f in source)
                source.extractall(tree,filter='data')
            print('Independent runner build',i,flush=True)
            binary=build(tree,epoch)
            files,count=payload(rev,args.node_package,binary,packaging)
            output=temp/f'{i}.tar.gz'
            write(output,files)
            shutil.rmtree(tree)
            if i==1:
                expected=sha(binary),sha(output.read_bytes())
            else:
                actual=sha(binary),sha(output.read_bytes())
                assert expected==actual,(expected,actual)
        with tarfile.open(output) as tar:
            tar.extractall(temp,filter='data')
        kit=temp/'Orange-Project'
        subprocess.run(['shasum','-a','256','-c','SHA256SUMS'],cwd=kit,stdout=subprocess.DEVNULL,check=True)
        for f in [kit/'orange-project',kit/'bin/llama-server']:
            subprocess.run(['codesign','--verify','--strict',f],check=True)
        path=args.out/('orange-project-macos-arm64-'+expected[1][:16]+'.tar.gz')
        if not path.exists():os.link(output,path)
        assert not path.is_symlink() and sha(path.read_bytes())==expected[1]
        print(json.dumps(dict(source=rev,packaging=packaging,binary=expected[0],sha256=expected[1],archive=path.name,
             rust_dependencies=count,clean_builds=2,backend=BACKEND,bytes=path.stat().st_size)))


if __name__=='__main__':main()
