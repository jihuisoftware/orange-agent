"""Private module creation, real 0.5B inference and offline publication checks."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from environment import ROOT,tool_environment

RUST='normalize must trim surrounding whitespace and lowercase the input. word_count counts words with split_whitespace().'
DART='normalize must trim whitespace and convert to lowercase. twice returns n multiplied by two.'
AUTO='normalize must trim whitespace and lowercase the input.'
DECL='src/labels.rs | pub fn normalize(s: &str) -> String;'
CODER='1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32'


def scenario(program,base,case,runtime,bridge,interactive):
    env,tools=tool_environment()
    home=base/'home'
    home.mkdir(mode=0o700)
    model=runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'
    env.update(HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()),
               ORANGE_CODER_GGUF=str(model),ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'))
    env.pop('ORANGE_CRATE_DIR',None)
    lang='dart' if case=='dart' else 'rust'
    dest='lib/labels.dart' if lang=='dart' else 'src/labels.rs'
    fixture=ROOT/'examples/project-create'/lang
    req=DART+'\nlib/labels.dart | String normalize(String s);\n' if lang=='dart' else RUST+'\n'+DECL+'\n'
    if interactive:
        assert case in ('dart','rust') and program.name=='Orange-Project.command'
        clone=base/'tools'
        shutil.copytree(program.parent,clone)
        program=clone/program.name
        folder=clone/'create'/lang
        assert all((folder/f.relative_to(fixture)).read_bytes()==f.read_bytes() for f in fixture.rglob('*') if f.is_file())
    else:
        folder=base/'sheet'
        shutil.copytree(fixture,folder)
    if case=='auto':
        (folder/'src/lib.rs').write_text('mod labels;\npub fn normalize(s: &str) -> String {\n    labels::normalize(s)\n}\npub fn word_count(text: &str) -> usize {\n    text.split_whitespace().count()\n}\n')
        test=folder/'tests/behavior.rs'
        test.write_text(test.read_text().replace('labels::normalize','normalize'))
        req=AUTO+'\n'
    if case=='multi':
        (folder/'src/lib.rs').write_text('// Two new public modules.\n')
        test=folder/'tests/behavior.rs'
        test.write_text(test.read_text().replace('normalize, word_count','normalize, counts::word_count'))
        req+='src/counts.rs | pub fn word_count(text: &str) -> usize;\n'
    if case=='uncovered':
        (folder/'tests/behavior.rs').write_text('#[test] fn signature_only(){let _:fn(&str)->String=demo::labels::normalize;}\n')
        req=AUTO+'\n'+DECL+'\n'
    report=folder/'orange-project.json'
    target=folder/dest
    def snapshot(at=folder):
        return {str(f.relative_to(at)):hashlib.sha256(f.read_bytes()).hexdigest() for f in at.rglob('*')
                if f.is_file() and f.name!='orange-project.json'}
    def invoke(action,*args,stdin='',code=0,at=folder,menu=False):
        argv=[program] if menu else [program,action,at,*args]
        child=subprocess.run(argv,input=stdin,env=env,cwd=base,text=True,capture_output=True,timeout=425)
        if child.returncode!=code:
            raise RuntimeError(f'{case} {action} exit={child.returncode} expected={code}\n{child.stderr[-900:]}\n{child.stdout[:850]}')
        return child
    old=snapshot()
    if case=='uncovered':
        for sig in ['../oops.rs | pub fn f() -> i32;', 'tests/new.rs | pub fn f() -> i32;',
                    'src/lib.rs | pub fn f() -> i32;', 'src/safe.rs | pub fn f() -> i32 {3}',
                    'src/safe.rs | pub unsafe fn f() -> i32;']:
            invoke('create',stdin='a task\n'+sig,code=2)
            assert snapshot()==old and not report.exists()
        rejection=invoke('create',stdin=req,code=2)
        assert 'tests do not exercise' in rejection.stderr and not report.exists() and snapshot()==old
        print('CREATE_NEGATIVE unsafeDenied=5 uncoveredDenied=true noReceipt=true',flush=True)
        return
    if interactive:
        req=('8' if lang=='dart' else '7')+'\n9\ny\ny\n'
    first=invoke('code' if case=='auto' else 'create',stdin=req,menu=interactive)
    proposal=json.loads(report.read_bytes())
    assert first.stderr.count('negative control failures=')==(2 if case=='multi' else 1)
    assert proposal['version']==(5 if lang=='dart' else 4) and proposal['phase']=='proposed' and proposal['files']==old==snapshot()
    assert not target.exists() and proposal['verified']['failed']==0
    assert proposal['verified']['passed']==(3 if lang=='rust' else 2)
    assert proposal['diff'].count('diff --git ')==(1 if case=='auto' else 3 if case=='multi' else 2)
    assert '--- /dev/null\n+++ b/new/'+dest in proposal['diff']
    trace=proposal['coding']
    assert trace['model_sha256']==CODER and list(trace['created'])==(['src/counts.rs',dest] if case=='multi' else [dest])
    assert trace['steps'][-1]['state']=='verified' and any(s['method']=='create' and s['path']==dest for s in trace['steps'])
    receipt=proposal['receipt']
    assert len(receipt)==64 and receipt in invoke('status').stdout
    if bridge and case=='rust' and not interactive:
        ui_env,ui=tool_environment()
        ui_env.update(ORANGE_CREATE_ROOT=str(base),ORANGE_CREATE_BRIDGE=str(bridge.resolve(strict=True)))
        subprocess.run([ui['flutter'],'--suppress-analytics','--no-version-check','test','--no-pub','--reporter',
                        'expanded','acceptance/creation_report_test.dart'],cwd=ROOT/'apps/desktop',env=ui_env,check=True,timeout=240)
    invoke('apply','0'*64,code=2)
    assert snapshot()==old
    target.write_text('external user edit\n')
    invoke('apply',receipt,code=2)
    assert target.read_text()=='external user edit\n'
    target.unlink()
    assert snapshot()==old
    invoke('apply',receipt)
    applied=json.loads(report.read_bytes())
    assert applied['phase']=='applied' and applied['files']==snapshot()
    assert applied['coding']==trace and applied['files'][dest]==trace['created'][dest]
    assert applied['verified']['failed']==0 and target.stat().st_mode&0o777==0o600
    invoke('apply',receipt,code=2)
    check=base/'independent'
    shutil.copytree(folder,check)
    if lang=='rust':
        imp='labels::normalize' if case in ('rust','multi') else 'normalize'
        counter='counts::word_count' if case=='multi' else 'word_count'
        (check/'tests/extra.rs').write_text(f'use demo::{{{imp},{counter}}};\n'+
          '#[test] fn independent(){for n in 0..32 {let text=format!("  OrAnGe  {}  ",n);assert_eq!(normalize(&text),format!("orange  {}",n));assert_eq!(word_count(&text),2);}}')
    else:
        (check/'test/extra_test.dart').write_text("""import '../lib/labels.dart';
import '../lib/count.dart';
void main(){ for (int i=0;i<32;i++){assert(normalize('  OrAnGe $i ')=='orange $i');assert(twice(i)==i*2);}}
""")
    invoke('check',at=check)
    extended=json.loads((check/'orange-project.json').read_bytes())
    assert extended['baseline']['failed']==0 and extended['baseline']['passed']==proposal['verified']['passed']+1
    undo=applied['receipt']
    held=base/'original'
    target.rename(held)
    shutil.copyfile(held,target)
    target.chmod(0o600)
    invoke('rollback',undo,code=2)
    assert snapshot()==applied['files']
    target.unlink()
    held.rename(target)
    invoke('rollback',undo)
    restored=json.loads(report.read_bytes())
    assert restored['phase']=='reverted' and restored['receipt'] is None and old==snapshot()==restored['files']
    assert restored['verified']['failed']==proposal['baseline']['failed']
    assert restored['verified']['diagnostics']==proposal['baseline']['diagnostics']
    if lang=='dart':
        assert proposal['baseline']['passed']==proposal['baseline']['failed']==0
        assert 'uri_does_not_exist' in proposal['baseline']['diagnostics']
    assert not target.exists() and 'no active change' in invoke('status').stdout
    invoke('rollback',undo,code=2)
    assert old==snapshot()
    print('CREATE_CASE',json.dumps(dict(name=case,interactive=interactive,created=sorted(trace['created']),independent_assertions=64,
          passed=applied['verified']['passed'],changes=proposal['diff'].count('diff --git '),methods=[s['method'] for s in trace['steps']],
          original_restored=True,identity_guard=True,duplicate_denied=True,negative_control=True,model=CODER)),flush=True)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--binary',required=True,type=Path)
    parser.add_argument('--runtime',required=True,type=Path)
    parser.add_argument('--bridge',type=Path)
    parser.add_argument('--case',choices=['auto','rust','dart','uncovered','multi'],required=True)
    parser.add_argument('--interactive',action='store_true')
    args=parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='oa-proj-',dir='/private/tmp') as tmp:
        scenario(args.binary.resolve(strict=True),Path(tmp),args.case,args.runtime.resolve(strict=True),args.bridge,args.interactive)
