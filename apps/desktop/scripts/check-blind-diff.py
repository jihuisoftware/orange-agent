"""Blind public-API compatibility test against the unchanged difflib 0.4.0 Rust sources.

The CLI sees an end-user requirement, upstream tests and four new reproductions.
Only the controller knows the expected edit set. Independent expected outputs
come from the Python standard library in a *separate* project after approval.
"""
import argparse
import difflib
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import tomllib

from environment import tool_environment
from project_review_case import review

PIN = '6184e33543162437515c2e2b48714794e37845ec9851711914eec9d308f6ebe8'
TASK = ('导出两种文本差异时，空日期不要输出多余的制表符，有日期时保留分隔符。'
        '上下文行数设为最大值时应该显示全部上下文，不能溢出或崩溃。保留原有换行和分段。')
REPRODUCE = r'''extern crate difflib;
#[test]
fn compact_labels() {
    assert_eq!(difflib::unified_diff(&["before\n"], &["after\n"], "v1", "v2", "", "", 1)[0], "--- v1\n");
}
#[test]
fn detailed_labels() {
    assert_eq!(difflib::context_diff(&["before\n"], &["after\n"], "v1", "v2", "", "", 1)[1], "--- v2\n");
}
#[test]
fn large_context() {
    let left = ["same\n","old\n","tail\n"];
    let right = ["same\n","new\n","tail\n"];
    let patch = difflib::unified_diff(&left, &right,"a","b","yesterday","today",usize::MAX);
    assert_eq!(patch.last().unwrap(), " tail\n");
}
#[test]
fn large_replacement() {
    let patch = difflib::context_diff(&["old\n"], &["new\n"],"a","b","yesterday","today",usize::MAX);
    assert_eq!(patch.last().unwrap(), "! new\n");
}
'''


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def files(root):
    return {str(p.relative_to(root)):sha(p) for p in root.rglob('*')
            if p.is_file() and p.name!='orange-project.json'}


def setup(crate,root):
    assert not crate.is_symlink() and sha(crate)==PIN
    root.mkdir()
    prefix='difflib-0.4.0/'
    with tarfile.open(crate) as source:
        manifest=source.extractfile(prefix+'Cargo.toml').read().decode()
        data=tomllib.loads(manifest)
        assert data['package']['version']=='0.4.0' and data['package']['license']=='MIT'
        assert set(data)=={'package','test'} and data['test']==[{'name':'tests'}]
        # Use default test discovery instead of the redundant explicit target.
        # No pre-edits to production Rust or to published tests.
        (root/'Cargo.toml').write_text(manifest.split('[[test]]')[0])
        for m in source:
            name=m.name.removeprefix(prefix)
            if name.startswith(('src/','tests/')):
                assert m.isfile() and m.size<=65536 and name.endswith('.rs') and '..' not in Path(name).parts
                out=root/name
                out.parent.mkdir(exist_ok=True)
                out.write_bytes(source.extractfile(m).read())
    assert len(files(root))==6
    (root/'Cargo.lock').write_text('version = 4\n\n[[package]]\nname = "difflib"\nversion = "0.4.0"\n')


def independent(path):
    rows=['extern crate difflib;']
    def lit(x):
        return json.dumps(x,ensure_ascii=False)
    for old,new in [(['x\n'],['x\n']), ([],['hello\n']), (['a\n','b\n'],['b\n']),
                    (['start\n','原文\n','middle\n','unchanged\n','end\n'],
                     ['start\n','改动\n','middle\n','unchanged\n','new\n'])]:
        for from_date,to_date in [('',''),('','2030'),('昨天',''),('left','right')]:
            for size in [0,1,3,2**64-1]:
                for mode in ('unified_diff','context_diff'):
                    target=getattr(difflib,mode)(old,new,'甲','乙',from_date,to_date,n=size)
                    expected=''.join(target)
                    n='usize::MAX' if size>100 else size
                    rows.append(f'#[test]\nfn variant_{len(rows)}() {{\n'
                                f'    let left:&[&str]=&{lit(old)};\n    let right:&[&str]=&{lit(new)};\n'
                                f'    assert_eq!(difflib::{mode}(left,right,"甲","乙",{lit(from_date)},{lit(to_date)},{n}).join(""),{lit(expected)});\n}}')
    path.write_text('\n'.join(rows)+'\n')
    return len(rows)-1


def exercise(a,base):
    project=base/'library'
    setup(a.crate,project)
    env,tools=tool_environment()
    runtime=a.runtime.resolve(strict=True)
    (base/'home').mkdir()
    env.update(HOME=str(base/'home'),ORANGE_CARGO=str(tools['cargo'].resolve()),
               ORANGE_EXPORT_REPORT='1',ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    exe=a.binary.resolve(strict=True)

    def call(action,*values,root=project,expected=0):
        r=subprocess.run([exe,action,root,*values],cwd=base,input=TASK+'\n',text=True,
                         env=env,timeout=390,capture_output=True)
        report=root/'orange-project.json'
        if r.returncode!=expected:
            print(r.stdout[-1750:],r.stderr[-700:],flush=True)
            if report.is_file():
                print((json.loads(report.read_bytes()).get('coding') or {}).get('steps'))
            raise RuntimeError((action,r.returncode))
        if expected!=2:return json.loads(report.read_bytes())

    original=files(project)
    upstream=call('check')['baseline']
    assert (upstream['passed'],upstream['failed'])==(13,0) and files(project)==original
    (project/'tests/export.rs').write_text(REPRODUCE)
    before=files(project)
    baseline=call('check',expected=1)['baseline']
    print('UNMODIFIED + REPRODUCTIONS',baseline['passed'],baseline['failed'],flush=True)
    assert 'attempt to add with overflow' in baseline['diagnostics']
    assert 'compact_labels ... FAILED' in baseline['diagnostics'] and 'detailed_labels ... FAILED' in baseline['diagnostics']
    assert (baseline['passed'],baseline['failed'])==(13,4)
    assert files(project)==before
    proposal=call('code')
    assert proposal['phase']=='proposed' and files(project)==before
    assert proposal['verified']['passed']==17 and proposal['verified']['failed']==0
    assert proposal['coding']['goal']==TASK
    trace=proposal['coding']['steps']
    assert all(s['method']=='model_guard' for s in trace)
    improved=[s for s in trace if s['state'] in ('improved','verified')]
    assert {s['symbol'] for s in improved}=={'unified_diff','context_diff','get_grouped_opcodes'}
    assert len(improved)==3 and improved[-1]['passed']==17
    assert [s['passed'] for s in improved]==sorted({s['passed'] for s in improved})
    print(json.dumps(trace),flush=True)
    for s in trace:
        assert s['symbol'] not in TASK and s['path'] not in TASK
    call('apply','0'*64,expected=2)
    assert before==files(project)
    neighbor=project/'src/utils.rs'
    old=neighbor.read_bytes()
    neighbor.write_bytes(old+b'\n// intervening developer edit\n')
    drift=files(project)
    call('apply',proposal['receipt'],expected=2)
    assert files(project)==drift
    neighbor.write_bytes(old)
    applied=call('apply',proposal['receipt'])
    assert applied['phase']=='applied'
    changed=files(project)
    assert changed.keys()==before.keys()
    assert {k for k in before if changed[k]!=before[k]}=={'src/lib.rs','src/sequencematcher.rs'}
    call('apply',proposal['receipt'],expected=2)
    assert changed==files(project)
    oracle=base/'oracle'
    shutil.copytree(project,oracle,ignore=shutil.ignore_patterns('orange-project.json'))
    count=independent(oracle/'tests/independent.rs')
    assert count==128
    result=call('check',root=oracle)['baseline']
    assert (result['passed'],result['failed'])==(17+count,0)
    undo=call('rollback',applied['receipt'])
    assert undo['phase']=='reverted' and undo['verified']['failed']==4 and files(project)==before
    if a.bridge:
        review(exe,project,a.bridge,env,tools,TASK,changed,blind=True)
    print(json.dumps(dict(before={k:v for k,v in before.items() if changed[k]!=v},
        after={k:v for k,v in changed.items() if before[k]!=v},
        model=proposal['coding']['model_sha256'],upstream_tests=upstream['passed'],failures=baseline['failed'],
        ui=a.bridge is not None,bridge=sha(a.bridge) if a.bridge else None,crate='difflib-0.4.0',source=PIN,input_unchanged=True,task=TASK,steps=trace,
        tests=17,independent=count,oracle='Python difflib',no_source_hints=True,
        runner=sha(exe),restored=True,stale_refused=True,replay_refused=True),ensure_ascii=False))


if __name__=='__main__':
    if not __debug__: raise RuntimeError('assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('--bridge',type=Path)
    for arg in ('crate','runtime','binary'):parser.add_argument('--'+arg,required=True,type=Path)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-unseen-') as folder:
        exercise(parser.parse_args(),Path(folder))
