"""Inject two regressions into a private full checkout. No model or network.
This is a runner test, not the independent V0.4 product acceptance."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
from environment import ROOT, tool_environment

def sha(data):
    return hashlib.sha256(data).hexdigest()

def snapshot(root):
    return {str(p.relative_to(root)):sha(p.read_bytes()) for p in root.rglob('*') if p.is_file()}

def setup(root):
    with tempfile.TemporaryFile() as stream:
        subprocess.run(['git','-C',ROOT,'archive','HEAD'],stdout=stream,check=True)
        stream.seek(0)
        with tarfile.open(fileobj=stream) as archive:
            archive.extractall(root,filter='data')
    app=root/'apps/desktop'
    test=app/'test/personal_labels_test.dart'
    with test.open('x') as out:
        out.write("""import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_task_status.dart';
import '../lib/run_phase.dart';
void main(){
  test('pending is not unknown',(){expect(taskStateLabel('unconfirmed'),'尚未收到回执');});
  test('recovery',(){expect(phaseLabel('recovery_required'),'需要核对未确认的执行');});
  test('finished',(){expect(phaseLabel('completed'),'已完成');});
}
""")
    correct=snapshot(root)
    fixes=[]
    for path,phrase in [('owned_task_status.dart','尚未收到回执'),('run_phase.dart','需要核对未确认的执行')]:
        p=app/'lib'/path
        text=p.read_text()
        assert text.count(phrase)==1
        p.write_text(text.replace(phrase,'未记录'))
        fixes.append(dict(key=sha(str(p.relative_to(root)).encode()),before='未记录',after=phrase))
    return str(test.relative_to(root)),correct,fixes

def exercise(base,exe,bridge):
    repo=base/'repo'
    test,correct,fixes=setup(repo)
    original=snapshot(repo)
    assert len(original)>300 and len(set(original.items())-set(correct.items()))==2
    home=base/'home'
    home.mkdir(mode=0o700)
    env,tools=tool_environment()
    env.pop('ORANGE_EXPORT_REPORT',None)
    env.update(ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()),HOME=str(home))

    if bridge:
        env.update(OA_SCOPE_CASE='1',OA_DESK_ROOT=str(base),OA_SYMBOL_HELPER=str(exe),
                   OA_DESK_BRIDGE=str(bridge.resolve(strict=True)))
        # Flutter uses its own tooling home. Only the child project tool
        # gets the isolated HOME selected by project_desk_test.dart.
        env.pop('HOME')
        subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
            '--reporter','expanded','acceptance/project_desk_test.dart','--name','bounded Flutter scope'],
            env=env,cwd=ROOT/'apps/desktop',timeout=540,check=True)
        assert original==snapshot(repo)
        print('PASS full repository restored',len(original))
        return

    def run(*args,rc=0,payload=None):
        r=subprocess.run([exe,args[0],repo,*args[1:]],input=json.dumps(payload) if payload else '',
                         text=True,env=env,cwd=base,timeout=165,capture_output=True)
        if r.returncode!=rc:raise RuntimeError(args[0],r.returncode,r.stdout[:950],r.stderr[:850])
        return r.stdout+r.stderr

    fail=run('check-set',test,rc=1)
    assert 'passed=1 failed=2' in fail
    fingerprint=fail.split('scope digest: ')[1].splitlines()[0]
    def propose(edits,rc=0):
        return run('patch-set',test,payload=dict(snapshot=fingerprint,edits=edits),rc=rc)
    for path in [test,'apps/desktop/pubspec.yaml','apps/desktop/lib/owned_model.dart']:
        assert 'invalid bounded replacement' in propose([dict(fixes[0],key=sha(path.encode()))],2)
    assert 'invalid bounded replacement' in propose([fixes[0]]*2,2)
    assert 'unresolved' in propose(fixes[:1],1)
    result=propose(fixes)
    assert 'recheck passed=3 failed=0' in result
    apply=result.split('apply digest: ')[1].splitlines()[0]
    assert original==snapshot(repo)
    print('SCOPE_PREVIEW failures=2 restricted=true incompleteDenied=true original=true',flush=True)
    run('apply','0'*64,rc=2)
    before=(repo/test).read_bytes()
    (repo/test).write_bytes(before+b'\n')
    run('apply',apply,rc=2)
    (repo/test).write_bytes(before)
    assert original==snapshot(repo)
    applied=run('apply',apply)
    assert 'recheck passed=3 failed=0' in applied
    rollback=applied.split('rollback digest: ')[1].splitlines()[0]
    run('apply',apply,rc=2)
    assert correct==snapshot(repo)
    assert 'passed=3 failed=0' in run('check-set',test)
    reverted=run('rollback',rollback)
    assert 'recheck passed=1 failed=2' in reverted
    run('rollback',rollback,rc=2)
    assert original==snapshot(repo)
    print('SCOPE_RESTORE files=%d edits=2 independent=3 staleDenied=true replayDenied=true restored=true'%len(original))

if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    parser.add_argument('--bridge',type=Path,help='Drive the desktop approval flow with the selected native library')
    args=parser.parse_args()
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-desk-case-') as tmp:
        exercise(Path(tmp),args.binary.resolve(strict=True),args.bridge)
