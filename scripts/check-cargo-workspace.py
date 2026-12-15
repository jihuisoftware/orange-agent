#!/usr/bin/env python3.12
"""Real frozen Cargo resolution, two same-named test targets, guarded edits and rollback."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import tomllib
from environment import APP,ROOT,tool_environment

GOAL=('Normalize labels by trimming whitespace and converting to lowercase. '
      'A label needs review if and only if it is empty after trimming.')
ENTRY='crates/labels/src/lib.rs'
SECOND='crates/review/src/lib.rs'


@contextmanager
def edit(path,change):
    before=path.read_bytes()
    path.write_bytes(change(before))
    try:yield
    finally:path.write_bytes(before)


def exercise(args,base):
    binary=args.binary.resolve(strict=True)
    runtime=args.runtime.resolve(strict=True)
    packaged=binary.name=='Orange-Project.command'
    project=base/'sheet'
    source=binary.parent/'workspace' if packaged else ROOT/'examples/project-workspace'
    shutil.copytree(source,project)
    if args.compiler:
        (project/ENTRY).write_text('pub fn normalize_label(value: &str) -> String {\n    value.trim().to_lowercase();\n}\n')
    home=base/'user'
    home.mkdir()
    crates=base/'archives'
    crates.mkdir()
    checksum=next(i['checksum'] for i in tomllib.loads((project/'Cargo.lock').read_text())['package'] if i['name']=='itoa')
    archive=crates/'itoa-1.0.18.crate'
    if packaged:
        upstream=binary.parent/'archives'/archive.name
    else:
        cache=Path(os.environ.get('CARGO_HOME',Path.home()/'.cargo'))/'registry/cache'
        upstream,=cache.glob('index.crates.io-*/'+archive.name)
    shutil.copyfile(upstream,archive)
    assert hashlib.sha256(archive.read_bytes()).hexdigest()==checksum
    env,tools=tool_environment()
    env.update(HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_CRATE_DIR=str(crates),ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    report=project/'orange-project.json'
    def run(action,*extra,expected=0,at=project,**variables):
        result=subprocess.run([binary,action,at,*extra],input=GOAL+'\n',env=dict(env,**variables),cwd=base,
                              timeout=450,text=True,capture_output=True)
        assert result.returncode==expected,(action,result.returncode,result.stderr[-820:],result.stdout[:500])
        if expected!=2:return json.loads((at/report.name).read_bytes())
        return result.stderr
    def hashes():
        return {str(p.relative_to(project)):hashlib.sha256(p.read_bytes()).hexdigest()
                for p in project.rglob('*') if p.is_file() and p!=report}
    before=hashes()
    assert len(before)==8
    assert 'missing offline archive' in run('check',expected=2,ORANGE_CRATE_DIR=str(home))
    with edit(archive,lambda data:data+b'changed'):
        assert 'checksum mismatch' in run('check',expected=2)
    with edit(project/'crates/review/Cargo.toml',lambda b:b.replace(b'../labels',b'../../../other')):
        assert 'outside project' in run('check',expected=2)
    with edit(project/'Cargo.lock',lambda b:b.replace(b'1.0.18',b'1.0.19')):
        run('check',expected=2)
    with edit(project/'Cargo.toml',lambda b:b.replace(b'1.0.18',b'1.0.17')):
        run('check',expected=2)
    link=project/'crates/extra'
    link.symlink_to(home)
    run('check',expected=2)
    link.unlink()
    assert not report.exists() and before==hashes()
    check=run('check',expected=1)
    if args.compiler:
        assert 'E0308' in check['baseline']['diagnostics'] and 'crates/labels/src/lib.rs' in check['baseline']['diagnostics']
        assert check['version']==3 and check['baseline']['passed']==check['baseline']['failed']==0
    else:
        assert (check['baseline']['passed'],check['baseline']['failed'])==(2,2)
        for package in ('labels','review'):assert f'crates/{package}/tests/rules.rs' in check['baseline']['diagnostics']
    print('CARGO_BASELINE compiler='+str(args.compiler)+' missing=true tampered=true escaped=true staleLock=true link=true',flush=True)
    proposal=run('code')
    assert proposal['phase']=='proposed' and proposal['verified']['passed']==4 and proposal['verified']['failed']==0
    assert proposal['files']==before==hashes() and proposal['diff'].count('diff --git ')==2
    expected_names=sorted(f'crates/{pkg}/tests/rules.rs::{fn}' for pkg in ('labels','review') for fn in ('behavior','boundary'))
    expected_digest=hashlib.sha256(json.dumps(expected_names,separators=(',',':')).encode()).hexdigest()
    assert proposal['coding']['suite_sha256']==expected_digest
    if args.bridge:
        ui,programs=tool_environment()
        ui.update(ORANGE_CARGO_WORKSPACE=str(base),ORANGE_CARGO_BRIDGE=str(args.bridge.resolve(strict=True)))
        subprocess.run([programs['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub','--reporter','expanded',
                        'acceptance/cargo_workspace_test.dart'],env=ui,cwd=APP,check=True,timeout=240)
    token=proposal['receipt']
    for f in (project/'Cargo.lock',project/'Cargo.toml',project/'crates/labels/Cargo.toml',
              project/'crates/review/tests/rules.rs',project/ENTRY,archive):
        with edit(f,lambda b:b+b'\n'):
            run('apply',token,expected=2)
        assert hashes()==before and json.loads(report.read_bytes())==proposal
    link.mkdir()
    run('apply',token,expected=2)
    link.rmdir()
    applied=run('apply',token)
    assert {k for k,v in hashes().items() if v!=before[k]}=={ENTRY,SECOND}
    assert applied['coding']==proposal['coding'] and applied['verified']['passed']==4
    run('apply',token,expected=2)
    fresh=base/'held-out'
    shutil.copytree(project,fresh)
    (fresh/'crates/review/tests/extra.rs').write_text('''#[test]
fn extra_cases(){
    for value in ["", "  ", "\\u{2003}", "服务 A", " Rust 2026 ", " A+B ", "ß", "🐱", "X\\nY"] {
        assert_eq!(review::needs_review(value),value.trim().is_empty());
        assert_eq!(labels::normalize_label(value),value.trim().to_lowercase());
    }
}
''')
    unseen=run('check',at=fresh)
    assert unseen['baseline']['passed']==5 and unseen['baseline']['failed']==0
    with edit(project/'crates/review/Cargo.toml',lambda b:b+b'\n'):
        run('rollback',applied['receipt'],expected=2)
    assert applied['files']==hashes()
    undo=run('rollback',applied['receipt'])
    assert undo['phase']=='reverted' and before==hashes()
    if args.compiler:assert undo['verified']==check['baseline']
    else:assert (undo['verified']['passed'],undo['verified']['failed'])==(2,2)
    run('rollback',applied['receipt'],expected=2)
    print('CARGO_WORKSPACE '+json.dumps(dict(compiler=args.compiler,source_files=len(before),dependency=checksum,
          target_inventory=expected_digest,steps=proposal['coding']['steps'],passed=4,held_out_assertions=18,
          modified=[ENTRY,SECOND],restored=True,stale_refused=True,replay_refused=True,ui=args.bridge is not None)))


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    parser.add_argument('--runtime',type=Path,required=True)
    parser.add_argument('--bridge',type=Path)
    parser.add_argument('--compiler',action='store_true')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-cargo-test-') as tmp:
        exercise(parser.parse_args(),Path(tmp))
