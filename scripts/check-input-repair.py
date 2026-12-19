"""Reproduce a real multi-file parser regression using unchanged published Rust sources.

Only library and integration tests run. The benchmark targets and their unrelated
dev dependencies are left out of the manifest in the temporary checkout.
"""
import argparse
from datetime import datetime, timezone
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

DATA=Path(__file__).parent/'project_cases'
PIN='135b12329e5e3ce057a9f972339ea52bc954fe1e9358ef27f95e89716fbc5424'
TASK='修复人工输入中的首尾空白问题。宽松时间戳和不带单位的单个零时长，粘贴时带空格、换行或全角空格也应与原值等价。严格时间戳仍须拒绝首尾空白，其余无效时长仍应报错并保留原字符串中的字节位置。'


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def inventory(project):
    return {p.relative_to(project).as_posix():sha(p) for p in project.rglob('*')
            if p.is_file() and p.name!='orange-project.json'}


def prepare(crate,project):
    assert not crate.is_symlink() and sha(crate)==PIN
    project.mkdir()
    with tarfile.open(crate) as archive:
        for member in archive:
            name=member.name.removeprefix('humantime-2.3.0/')
            if name.startswith('src/') or name in ('LICENSE-MIT','LICENSE-APACHE','Cargo.toml'):
                assert member.isfile() and not '..' in name and member.size<=131072
                path=project/name
                path.parent.mkdir(exist_ok=True,parents=True)
                path.write_bytes(archive.extractfile(member).read())
    assert len(list((project/'src').glob('*.rs')))==4
    manifest=project/'Cargo.toml'
    text=manifest.read_text().split('[[bench]]')[0]
    for name in ('autobins','autolib','autotests'):
        text=text.replace(name+' = false',name+' = true')
    manifest.write_text(text+"""
[dev-dependencies]
rand = "=0.9.5"
time = {version="=0.3.47",features=["formatting"]}
""")
    assert sha(manifest)=='74bfdd6e675a6d8b4b4d6e1c3d7ad3d24f98c5b3be49a08bb5c174d177ccf664'
    lock=project/'Cargo.lock'
    shutil.copyfile(DATA/'humantime-2.3.0.lock',lock)
    assert sha(lock)=='85d1c0c37c30bd62763c695cdbe1c50369f86436fe7c0d6f0bf6fa699613be42'
    for pkg in tomllib.loads(lock.read_text())['package']:
        if 'source' in pkg:
            dep=crate.parent/(pkg['name']+'-'+pkg['version']+'.crate')
            assert not dep.is_symlink() and sha(dep)==pkg['checksum']


def independent(path):
    # Only generated after applying the inspected patch to a disposable copy.
    # UTC epochs come from Python's standard library, not the candidate parser.
    header='use std::time::{Duration, UNIX_EPOCH};\n'
    tests=[]
    def check(source):
        tests.append('#[test] fn independent_'+str(len(tests))+'(){'+source+'}\n')
    def lit(s):
        return json.dumps(s,ensure_ascii=False)
    for prefix,suffix in [(' ',' '),('\t',''),('','\n'),('\u3000','\u2003'),('\n ','\r\n')]:
        for date in ('1970-01-01','1999-12-31','2000-02-29','2024-02-29','2037-11-29'):
            for tail in (' 01:02:03','T17:59:43Z','T23:00:00+00:00'):
                instant=datetime.fromisoformat(date+tail).replace(tzinfo=timezone.utc)
                padded=lit(prefix+date+tail+suffix)
                check('assert_eq!(humantime::parse_rfc3339_weak('+padded+'),Ok(UNIX_EPOCH+Duration::from_secs('+
                      str(int(instant.timestamp()))+')));assert!(humantime::parse_rfc3339('+padded+').is_err());')
        for invalid in ['2025-02-29','2000-00-01','2004-12-32']:
            check('assert!(humantime::parse_rfc3339_weak('+lit(prefix+invalid+'T00:00:00Z'+suffix)+').is_err());')
        for raw,seconds in [('0',0),('3s',3),('1h 4m',3840),('12hour',43200)]:
            check('assert_eq!(humantime::parse_duration('+lit(prefix+raw+suffix)+'),Ok(Duration::from_secs('+str(seconds)+')));')
        for invalid in ('','00','42'):
            check('assert!(humantime::parse_duration('+lit(prefix+invalid+suffix)+').is_err());')
        for unit in ('badunit','q'):
            check('let raw='+lit(prefix+'13'+unit+suffix)+';match humantime::parse_duration(raw){'+
                  'Err(humantime::DurationError::UnknownUnit{start,end,..})=>assert_eq!(&raw[start..end],'+lit(unit)+'),_=>panic!()}')
    path.write_text(header+''.join(tests))
    return len(tests)


def run(args,base):
    project=base/'input'
    prepare(args.crate,project)
    runtime=args.runtime.resolve(strict=True)
    binary=args.binary.resolve(strict=True)
    home=base/'home'
    home.mkdir(mode=0o700)
    env,tools=tool_environment()
    env.update(HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_CRATE_DIR=str(args.crate.parent.resolve()),
               ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    def call(action,*values,root=project,expected=0):
        r=subprocess.run([binary,action,root,*values],input=TASK+'\n',text=True,cwd=base,
                         capture_output=True,env=env,timeout=390)
        if r.returncode!=expected:
            print(r.stdout[-1050:],r.stderr[-450:],flush=True)
            raise RuntimeError((action,r.returncode))
        if expected!=2:return json.loads((root/'orange-project.json').read_text())

    unmodified=inventory(project)
    upstream=call('check')['baseline']
    assert (upstream['passed'],upstream['failed'])==(38,0) and inventory(project)==unmodified
    (project/'tests').mkdir()
    shutil.copyfile(DATA/'paste.rs',project/'tests/paste.rs')
    before=inventory(project)
    baseline=call('check',expected=1)['baseline']
    assert (baseline['passed'],baseline['failed'])==(40,2)
    assert all('test '+name+' ... FAILED' in baseline['diagnostics'] for name in ['pasted_timestamp','pasted_zero'])
    print('UPSTREAM unmodified=38 baseline=40 failures=2',flush=True)
    proposal=call('code')
    assert inventory(project)==before and proposal['phase']=='proposed'
    assert proposal['verified']['passed']==42 and proposal['verified']['failed']==0
    trace=proposal['coding']
    assert trace['goal']==TASK
    steps=trace['steps']
    assert all(t['method']=='model_text' and t['symbol'] not in TASK and t['path'] not in TASK for t in steps)
    useful=[t for t in steps if t['state'] in ('improved','verified')]
    assert [t['passed'] for t in useful]==[41,42] and useful[-1]['state']=='verified'
    assert {t['symbol'] for t in useful}=={'parse_duration','parse_rfc3339_weak'}
    print('PROPOSAL',json.dumps(steps),flush=True)
    call('apply','0'*64,expected=2)
    assert inventory(project)==before
    other=project/'src/wrapper.rs'
    prior=other.read_bytes()
    other.write_bytes(prior+b'\n// intervening edit\n')
    stale=inventory(project)
    call('apply',proposal['receipt'],expected=2)
    assert inventory(project)==stale
    other.write_bytes(prior)
    applied=call('apply',proposal['receipt'])
    assert applied['phase']=='applied'
    changed=inventory(project)
    paths=sorted(k for k in before if before[k]!=changed[k])
    assert changed.keys()==before.keys() and paths==['src/date.rs','src/duration.rs']
    call('apply',proposal['receipt'],expected=2)
    assert inventory(project)==changed
    oracle=base/'independent'
    shutil.copytree(project,oracle,ignore=shutil.ignore_patterns('orange-project.json'))
    count=independent(oracle/'tests/independent.rs')
    assert count==135
    verified=call('check',root=oracle)['baseline']
    assert (verified['passed'],verified['failed'])==(42+count,0)
    undo=call('rollback',applied['receipt'])
    assert undo['phase']=='reverted' and undo['verified']['failed']==2 and inventory(project)==before
    print('ORACLE cases=135 staleDenied=true replayDenied=true reverted=true',flush=True)
    if args.bridge:
        review(binary,project,args.bridge,env,tools,TASK,changed,external=dict(
            passed=40,failed=2,total=42,paths=paths,symbols=sorted({s['symbol'] for s in useful})))
    print(json.dumps(dict(crate='humantime-2.3.0',source=PIN,runner=sha(binary),ui=bool(args.bridge),
        bridge=sha(args.bridge) if args.bridge else None,before=before,after=changed,task=TASK,
        steps=steps,model=trace['model_sha256'],upstream=38,passing=42,independent=count,rolled_back=True,
        wrong_approval_denied=True,stale_denied=True,replay_denied=True,unseen=False),ensure_ascii=False))


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    for name in ('binary','crate','runtime'):parser.add_argument('--'+name,required=True,type=Path)
    parser.add_argument('--bridge',type=Path)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-input-') as folder:
        run(parser.parse_args(),Path(folder))
