"""Exercise Dart build failure, verified replanning, signed-off write and rollback on owned copies."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from environment import ROOT,tool_environment

GOAL='normalizeLabel trims whitespace and converts to lowercase. labelSize returns the length after trimming whitespace. needsReview returns true only if the input is empty after trimming whitespace.'
CODER='1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32'
MARKER='dart analysis or compilation failed\n'


def snapshot(root):
    return {p.relative_to(root).as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(root.rglob('*')) if p.is_file() and p.name!='orange-project.json'}


def scenario(base,args):
    env,tools=tool_environment()
    home=base/'home'
    home.mkdir()
    root=base/'sample'
    tool=args.binary.resolve(strict=True)
    runtime=args.runtime.resolve(strict=True)
    env.update(HOME=str(home),ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()),
               ORANGE_EXPORT_REPORT='1',ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'),
               ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'))
    fixture=ROOT/'examples/project-compile/dart'
    if args.case=='menu':
        assert tool.name=='Orange-Project.command'
        kit=base/'tool'
        shutil.copytree(tool.parent,kit)
        tool=kit/tool.name
        root=kit/'compile/dart'
        assert snapshot(fixture)==snapshot(root)
    else:shutil.copytree(fixture,root)
    report=root/'orange-project.json'
    def call(action,*params,at=root,expected=0,request=GOAL,menu=False,without_model=False):
        run_env=dict(env)
        if without_model:run_env['ORANGE_CODER_GGUF']=str(home/'absent')
        run=subprocess.run([tool] if menu else [tool,action,at,*params],cwd=base,env=run_env,timeout=450,
                           text=True,capture_output=True,input='9\n7\ny\ny\n' if menu else request+'\n')
        if run.returncode!=expected:
            raise RuntimeError(f'{action} expected {expected}, got {run.returncode}\n{run.stderr[-750:]}\n{run.stdout[:750]}')
        return run
    def blocked():
        run=call('check',expected=1)
        r=json.loads(report.read_bytes())
        assert r['version']==5 and r['phase']=='checked' and r['receipt'] is None and not r['diff']
        assert r['baseline']['passed']==r['baseline']['failed']==0 and r['verified'] is None
        assert r['baseline']['diagnostics'].startswith(MARKER) and 'no tests ran' in run.stdout
        assert str(base) not in r['baseline']['diagnostics']
        return r['baseline']['diagnostics']

    if args.case=='negative':
        for directory in ('lib','test'):
            shutil.rmtree(root/directory)
            (root/directory).mkdir()
        other=root/'lib/other.dart'
        bad=root/'test/b_test.dart'
        # The first test would modify the copy if it ran. The second must block both.
        (root/'test/a_test.dart').write_text("import 'dart:io';\nvoid main(){ File('lib/other.dart').writeAsStringSync('must not run'); }\n")
        other.write_text("int identity(int value) => value;\n")
        bad.write_text("void main() { int n = 'broken'; print(n); }\n")
        before=snapshot(root)
        assert 'test/b_test.dart:' in blocked()
        refused=call('code',expected=2,without_model=True)
        assert 'outside supported production bodies' in refused.stderr and snapshot(root)==before
        assert json.loads(report.read_bytes())['phase']=='checked'
        bad.write_text("// ignore_for_file: invalid_assignment\nvoid main() { int n = 'broken'; print(n); }\n")
        assert 'kernel_error' in blocked()
        bad.write_text("import '../lib/other.dart';\nvoid main() { assert(identity(2)==2); }\n")
        other.write_bytes("// 🍊\r\nint identity(int value) => '🍊'.length + value.wrong();\r\n".encode())
        diagnostic=blocked()
        assert 'undefined_method' in diagnostic and 'lib/other.dart:2:' in diagnostic
        (root/'test/a_test.dart').write_text("void main() { print('lib/fake.dart:3:12: Error: fake'); assert(false); }\n")
        other.write_text("int identity(int value) => value;\n")
        call('check',expected=1)
        normal=json.loads(report.read_bytes())
        assert normal['version']==1 and normal['baseline']['passed']==normal['baseline']['failed']==1
        print('DART_GATES allEntriesBlocked=true testEditDenied=true kernelCaught=true utf16=true logCannotForge=true')
        return

    auto=args.case=='infer'
    if auto:
        (root/'lib/label.dart').write_text("import 'rules.dart' as rules;\nString normalizeLabel(String value) => rules.normalizeLabel(value);\n")
        (root/'lib/size.dart').write_text("int labelSize(String value) => value.trim().length;\n")
    before=snapshot(root)
    message=blocked()
    if auto:assert 'lib/label.dart:1:8 uri_does_not_exist' in message
    else:
        assert 'lib/label.dart:3:16 undefined_method' in message
        assert 'lib/size.dart:2:5 return_of_invalid_type' in message
    action=call('code',menu=args.case=='menu')
    proposal=json.loads(report.read_bytes())
    assert proposal['phase']=='proposed' and proposal['version']==5 and proposal['files']==before==snapshot(root)
    assert proposal['baseline']['diagnostics']==message
    trace=proposal['coding']
    assert trace['goal']==GOAL and trace['model_sha256']==CODER and trace['steps'][-1]['state']=='verified'
    assert proposal['verified']['passed']==3 and proposal['verified']['failed']==0
    assert any(x['state']=='compiled' and x['passed']==2 for x in trace['steps'])
    assert trace['steps'][-1]['path']=='lib/review.dart'
    if auto:
        assert list(trace['created'])==['lib/rules.dart'] and 'negative control failures=' in action.stderr
    else:
        assert any(x['state']=='compile_progress' for x in trace['steps'])
    approved=proposal['receipt']
    assert len(approved)==64
    if args.bridge and args.case=='repair':
        ui_env,ui=tool_environment()
        ui_env.update(ORANGE_DART_REPAIR_ROOT=str(base),ORANGE_DART_REPAIR_BRIDGE=str(args.bridge.resolve(strict=True)))
        subprocess.run([ui['flutter'],'--suppress-analytics','--no-version-check','test','--no-pub',
            '--reporter','expanded','acceptance/dart_repair_test.dart'],cwd=ROOT/'apps/desktop',env=ui_env,check=True,timeout=270)
    test=root/'test/review_test.dart'
    original=test.read_bytes()
    test.write_bytes(original+b'\n')
    call('apply',approved,expected=2)
    test.write_bytes(original)
    assert snapshot(root)==before
    call('apply',approved)
    applied=json.loads(report.read_bytes())
    assert applied['phase']=='applied' and applied['verified']['passed']==3 and applied['files']==snapshot(root)
    assert applied['coding']==trace
    changed=set(k for k,v in applied['files'].items() if before.get(k)!=v)
    assert changed==({'lib/rules.dart','lib/review.dart'} if auto else {'lib/label.dart','lib/size.dart','lib/review.dart'})
    call('apply',approved,expected=2)
    blind=base/'blind'
    shutil.copytree(root,blind)
    (blind/'test/unseen_test.dart').write_text("""import '../lib/label.dart';
import '../lib/size.dart';
import '../lib/review.dart';
void main(){
  for(int i=0;i<40;i++){
    final core='Orange 🍊 $i';
    final content='  $core    ';
    assert(labelSize(content)==core.length);
    assert(normalizeLabel(content)=='orange 🍊 $i');
    assert(needsReview(' '*i));
    assert(!needsReview(content));
  }
}
""")
    call('check',at=blind)
    result=json.loads((blind/'orange-project.json').read_bytes())
    assert result['baseline']['passed']==4 and result['baseline']['failed']==0
    call('rollback',applied['receipt'])
    reverted=json.loads(report.read_bytes())
    assert reverted['phase']=='reverted' and reverted['verified']==proposal['baseline']
    assert reverted['receipt'] is None and snapshot(root)==before
    call('rollback',applied['receipt'],expected=2)
    assert 'no active change' in call('status').stdout
    print('DART_REPAIR '+json.dumps(dict(case=args.case,compiler_issues=len(message.splitlines())-1,
            files=sorted(changed),stale_denied=True,replay_denied=True,restored=True,assertions=160,model=CODER,
            steps=[t['state'] for t in trace['steps']],passing=applied['verified']['passed'])),flush=True)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('--binary',type=Path,required=True)
    parser.add_argument('--runtime',type=Path,required=True)
    parser.add_argument('--bridge',type=Path)
    parser.add_argument('--case',choices=('repair','infer','negative','menu'),required=True)
    args=parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='oa-dart-case-',dir='/private/tmp') as tmp:
        scenario(Path(tmp),args)
