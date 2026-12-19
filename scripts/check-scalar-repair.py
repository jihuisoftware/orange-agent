"""Test a stuck local model on pinned Dart sources, then check independent numerical boundaries."""
import argparse
from fractions import Fraction
import hashlib
import itertools
import json
import math
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

from environment import tool_environment
from project_review_case import review

LIB='e6389fa52cefcf5ae0a30cd993aac455a44371608d9b16b087380159ddeaf89f'
TESTS='4b6e1a73268a9cfbec2d3e30a7f7e7d23413ae8d747dc584d9b9a40bfad4ed2b'
TASK=('Fix scalar linear interpolation in both precisions. Very large finite endpoints with opposite '
      'signs overflow during subtraction, even at the midpoint. Use the GLSL weighted sum of the '
      'endpoints with complementary weights. Keep extrapolation outside the unit interval.')
UNITS=('vector_math','vector_math_64')
REPRO="""import 'package:vector_math/%s.dart';
void main(){
  assert(mix(2.5,3.0,1.0)==3.0);
  assert(mix(1.0,3.0,0.5)==2.0);
  assert(mix(2.5,3.0,0.0)==2.5);
  assert(mix(-1.0,0.0,2.0)==1.0);
  assert(mix(-1e308,1e308,0.5)==0.0);
  assert(mix(1e308,-1e308,0.0)==1e308);
  assert(mix(-1e308,1e308,1.0)==1e308);
}
"""


def sha(p):
    with p.open('rb') as f:
        return hashlib.file_digest(f,'sha256').hexdigest()


def inventory(root,pattern='*'):
    return {p.relative_to(root).as_posix():sha(p) for p in root.rglob(pattern)
            if p.is_file() and p.name!='orange-project.json'}


def tree(root):
    return hashlib.sha256(json.dumps(inventory(root,'*.dart'),sort_keys=True).encode()).hexdigest()


def checked(command,path,env):
    p=subprocess.run(command,cwd=path,env=env,timeout=300,capture_output=True,text=True)
    if p.returncode:
        print(p.stdout[-900:],p.stderr[-500:],flush=True)
        raise RuntimeError(command[1])
    return p.stdout


def upstream(source,lib,manifest,path,env):
    path.mkdir()
    shutil.copytree(source/'test',path/'test')
    shutil.copytree(lib,path/'lib')
    (path/'pubspec.yaml').write_text(manifest+'dev_dependencies:\n  test: 1.31.1\n')
    dart=env['ORANGE_DART']
    checked([dart,'pub','get','--offline','--no-precompile'],path,env)
    log=checked([dart,'test','--reporter=expanded','-j','2'],path,env)
    assert '+252: All tests passed!' in log
    assert tree(path/'test')==TESTS and tree(path/'lib')==tree(lib)
    return sha(path/'pubspec.lock')


def boundaries(path):
    # Rational math is independent of both evaluation orders in the candidate.
    # Test all representable target values including equal-sign extrapolation.
    endpoints=[-sys.float_info.max,-1e308,-3.5,0.0,1e-295,3.5,1e308,sys.float_info.max]
    weights=[-2.,-1.,0.,0.125,0.25,0.5,0.75,1.,2.]
    rows=[]
    for x,y,t in itertools.product(endpoints,endpoints,weights):
        try:
            expected=float(Fraction(x)+(Fraction(y)-Fraction(x))*Fraction(t))
        except OverflowError:
            continue
        assert math.isfinite(expected)
        rows.append(f'  check({x!r}, {y!r}, {t!r}, {expected!r}, {math.ulp(expected)*8!r});')
    assert len(rows)>400
    for unit in UNITS:
        (path/(unit+'_limits_test.dart')).write_text(f"import 'package:vector_math/{unit}.dart';\n"+"""
void check(double x, double y, double t, double expected, double error) {
  final value = mix(x,y,t);
  if(!value.isFinite || (value - expected).abs() > error) {
    throw StateError('$x, $y, $t -> $value expected $expected');
  }
}
void main(){
"""+'\n'.join(rows)+'\n}\n')
    return 2*len(rows)


def exercise(a,base):
    env,tools=tool_environment()
    runtime=a.runtime.resolve(strict=True)
    source=Path(env['PUB_CACHE'])/'hosted/pub.dev/vector_math-2.4.0'
    assert not any(p.is_symlink() for p in source.rglob('*'))
    assert tree(source/'lib')==LIB and tree(source/'test')==TESTS
    assert len(inventory(source/'lib'))==73
    manifest=(source/'pubspec.yaml').read_text().split('dev_dependencies:')[0]
    assert 'name: vector_math\n' in manifest and 'version: 2.4.0\n' in manifest
    root=base/'library'
    home=base/'home'
    home.mkdir(mode=0o700)
    root.mkdir()
    shutil.copytree(source/'lib',root/'lib')
    shutil.copyfile(source/'LICENSE',root/'LICENSE')
    (root/'pubspec.yaml').write_text(manifest)
    (root/'test').mkdir()
    for unit in UNITS:
        (root/'test'/(unit+'_test.dart')).write_text(REPRO%unit)
    binary=a.binary.resolve(strict=True)
    env.update(HOME=str(home),ORANGE_EXPORT_REPORT='1',
               ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()),
               ORANGE_CARGO=str(tools['cargo'].resolve()),
               ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))

    def call(op,*values,folder=root,expected=0):
        result=subprocess.run([binary,op,folder,*values],cwd=base,text=True,capture_output=True,
                              env=env,input=TASK+'\n',timeout=390)
        if result.returncode!=expected:
            print(result.stdout[-1200:],result.stderr[-470:],flush=True)
            raise RuntimeError((op,result.returncode))
        if expected!=2:return json.loads((folder/'orange-project.json').read_text())

    before=inventory(root)
    lock=upstream(source,root/'lib',manifest,base/'upstream',env)
    first=call('check',expected=1)['baseline']
    assert (first['passed'],first['failed'])==(0,2)
    assert all(f"test/{unit}_test.dart': Failed assertion: line 7 pos 10:" in first['diagnostics'] for unit in UNITS)
    print('SCALAR_BASE published=252 regressions=2',flush=True)
    proposal=call('code')
    assert proposal['phase']=='proposed' and inventory(root)==before
    assert proposal['verified']['passed']==2 and proposal['verified']['failed']==0
    steps=proposal['coding']['steps']
    paths=[f'lib/src/{unit}/utilities.dart' for unit in UNITS]
    assert proposal['coding']['goal']==TASK and [s['path'] for s in steps]==paths
    assert [s['passed'] for s in steps]==[1,2] and [s['state'] for s in steps]==['improved','verified']
    assert all(s['method']=='regroup' and s['symbol']=='mix' and s['symbol'] not in TASK and s['path'] not in TASK for s in steps)
    call('apply','0'*64,expected=2)
    assert inventory(root)==before
    other=root/'lib/vector_math.dart'
    original=other.read_bytes()
    other.write_bytes(original+b'\n// developer edit\n')
    drift=inventory(root)
    call('apply',proposal['receipt'],expected=2)
    assert inventory(root)==drift
    other.write_bytes(original)
    published=call('apply',proposal['receipt'])
    assert published['phase']=='applied'
    after=inventory(root)
    assert after.keys()==before.keys() and sorted(k for k in after if before[k]!=after[k])==paths
    call('apply',proposal['receipt'],expected=2)
    assert inventory(root)==after
    copied=base/'boundary'
    shutil.copytree(root,copied,ignore=shutil.ignore_patterns('orange-project.json'))
    count=boundaries(copied/'test')
    extra=call('check',folder=copied)['baseline']
    assert (extra['passed'],extra['failed'])==(4,0)
    assert upstream(source,root/'lib',manifest,base/'independent',env)==lock
    undo=call('rollback',published['receipt'])
    assert undo['phase']=='reverted' and undo['verified']['failed']==2 and inventory(root)==before
    print(f'SCALAR_CHECKS published=252 limits={count} staleDenied=true replayDenied=true restored=true',flush=True)
    if a.bridge:
        review(binary,root,a.bridge,env,tools,TASK,after,
               external=dict(paths=paths,symbols=['mix'],total=2,passed=0,failed=2,numeric=True,
                             assertions=[f'test/{u}_test.dart' for u in UNITS]))
    print(json.dumps(dict(package='vector_math-2.4.0',library=LIB,tests=TESTS,lock=lock,task=TASK,
        steps=steps,model=proposal['coding']['model_sha256'],runner=sha(binary),
        bridge=sha(a.bridge) if a.bridge else None,upstream_before=252,upstream_after=252,
        reproduced=2,independent=count,restored=True,replay_denied=True,stale_denied=True,
        invalid_approval_denied=True,unseen=False,before={p:before[p] for p in paths},after={p:after[p] for p in paths})))


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    for name in ('binary','runtime'):parser.add_argument('--'+name,type=Path,required=True)
    parser.add_argument('--bridge',type=Path)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-scalar-') as folder:
        exercise(parser.parse_args(),Path(folder))
