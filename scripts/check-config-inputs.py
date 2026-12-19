"""Regression from the frozen build 100 probe. Only the two original parsing functions and their errors."""
import argparse
import hashlib
import json
import shutil
import subprocess
import tarfile
import tempfile
from pathlib import Path

from environment import tool_environment
from project_review_case import review

parser=argparse.ArgumentParser(description=__doc__)
for key in ('archive','runtime','binary','bridge'):
    parser.add_argument('--'+key,type=Path,required=key!='bridge')
args=parser.parse_args()
archive=args.archive.resolve(strict=True)
runtime=args.runtime.resolve(strict=True)
binary=args.binary.resolve(strict=True)
bridge=args.bridge.resolve(strict=True) if args.bridge else None
if not __debug__:raise RuntimeError('Assertions required')
goal="Allow surrounding whitespace on pasted settings for compression threshold and maximum retry attempts. Keep zero valid for the threshold only, reject overflow and preserve error details."
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
assert sha(archive)=='b8d7b388a9fc3a6db15a5ec778c38b354eff1364882c94d08e0252f7a47dcaa4'
def excerpt(src,start,end):
    text=source.extractfile('aws-config-1.12.0/src/'+src+'.rs').read().decode()
    return '\n'.join(text.splitlines()[start-1:end])+'\n'

with tempfile.TemporaryDirectory() as tmp, tarfile.open(archive) as source:
    base=Path(tmp)
    root=base/'config'
    src=root/'src'
    src.mkdir(parents=True)
    (root/'LICENSE').write_bytes(source.extractfile('aws-config-1.12.0/LICENSE').read())
    (root/'Cargo.toml').write_text('[package]\nname = "config-input"\nversion = "0.1.0"\nedition = "2021"\n')
    (root/'Cargo.lock').write_text('version = 4\n\n[[package]]\nname = "config-input"\nversion = "0.1.0"\n')
    (src/'lib.rs').write_text('mod environment;\nmod retry_config;\n')
    notice=excerpt('environment/mod',1,4)
    (src/'environment.rs').write_text(notice+excerpt('environment/mod',8,9)+excerpt('environment/mod',44,61)+'''
#[cfg(test)]
impl PartialEq for InvalidUintValue {
    fn eq(&self,other:&Self)->bool { self.value==other.value }
}
#[test]
fn original_setting(){
    assert_eq!(parse_uint("0"),Ok(0));
    assert_eq!(parse_uint(" 2 5 ").unwrap_err().value," 2 5 ");
}
''')
    (src/'retry_config.rs').write_text(notice+'use std::num::ParseIntError;\n'+excerpt('retry',24,25)+excerpt('retry',31,44)+'''
impl From<RetryConfigErrorKind> for RetryConfigError {
    fn from(kind: RetryConfigErrorKind)->Self {Self {kind}}
}
#[cfg(test)]
impl PartialEq for RetryConfigError {
    fn eq(&self,other:&Self)->bool {format!("{:?}",self)==format!("{:?}",other)}
}
'''+excerpt('default_provider/retry_config',148,154)+'''
#[test]
fn original_setting(){
    assert_eq!(validate_max_attempts("3"),Ok(3));
    assert!(matches!(validate_max_attempts("0").unwrap_err().kind,RetryConfigErrorKind::MaxAttemptsMustNotBeZero));
}
''')
    env,tools=tool_environment()
    home=base/'home'
    home.mkdir(mode=0o700)
    env.update(HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_CRATE_DIR=str(archive.parent),ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    def files():return {p.relative_to(root).as_posix():sha(p) for p in sorted(root.rglob('*')) if p.is_file() and p.name!='orange-project.json'}
    def run(action,*args,project=root,expected=(0,)):
        r=subprocess.run([binary,action,project,*args],cwd=base,input=goal+'\n',env=env,text=True,capture_output=True,timeout=390)
        if r.returncode not in expected:raise RuntimeError(r.returncode,r.stdout[-850:],r.stderr[-440:])
        return json.loads((project/'orange-project.json').read_text())
    original=run('check')['baseline']
    assert original['passed']==2 and not original['failed'],original
    def test(name,fn,arg,num):
        with (src/(name+'.rs')).open('a') as f:
            f.write('\n#[test]\nfn pasted_setting(){\n    assert_eq!('+fn+'("'+arg+'"),Ok('+str(num)+'));\n}\n')
    test('environment','parse_uint',r'\t1024 ',1024)
    test('retry_config','validate_max_attempts',r' 4\n',4)
    before=files()
    failing=run('check',expected=(1,))['baseline']
    assert failing['failed']==failing['passed']==2
    report=run('code',expected=(0,1))
    assert before==files()
    case=dict(crate=archive.name,source=sha(archive),goal=goal,runner=sha(binary),before=before,phase=report['phase'],
              steps=report['coding']['steps'],model=report['coding']['model_sha256'],unmodified=True,original=2,failed=2,reviewed=False)
    if report['phase']!='proposed':
        raise RuntimeError(case)
    assert report['verified']['passed']==4 and report['verified']['failed']==0
    assert [(s['method'],s['state'],s['passed']) for s in case['steps']]==[
        ('model_text','improved',3),('model_text','verified',4)]
    assert all(s['path'] not in goal and s['symbol'] not in goal for s in case['steps'])
    original_text={p.name:p.read_text() for p in src.glob('*.rs')}
    applied=run('apply',report['receipt'])
    after=files()
    paths=sorted(k for k in before if before[k]!=after[k])
    assert paths==['src/environment.rs','src/retry_config.rs']
    for stem,variable in [('environment','value'),('retry_config','max_attempts')]:
        name=stem+'.rs'
        needle=variable+'.parse::<u32>()'
        assert original_text[name].count(needle)==1
        assert (src/name).read_text()==original_text[name].replace(needle,variable+'.trim().parse::<u32>()')
    oracle=base/'independent'
    shutil.copytree(root,oracle,ignore=shutil.ignore_patterns('orange-project.json'))
    for name,fn in [('environment','parse_uint'),('retry_config','validate_max_attempts')]:
        path=oracle/'src'/(name+'.rs')
        saved=path.read_bytes()
        with path.open('a') as f:
            f.write('\n#[test]\nfn independent(){\n')
            for token in ['1','321','4294967295','+17']:
                f.write('assert_eq!('+fn+'("　'+token+'\\n"),Ok('+str(int(token))+'));\n')
            for token in ['4294967296','-1','1 2','0.5',' ', 'abc']:
                f.write('assert!('+fn+'(" '+token+' ").is_err());\n')
            if name=='environment':f.write('assert_eq!(parse_uint(" 0 "),Ok(0));assert_eq!(parse_uint(" x ").unwrap_err().value," x ");')
            else:f.write('assert!(matches!(validate_max_attempts(" 0 ").unwrap_err().kind,RetryConfigErrorKind::MaxAttemptsMustNotBeZero));')
            f.write('}\n')
        oracle_result=run('check',project=oracle)['baseline']
        assert (oracle_result['passed'],oracle_result['failed'])==(5,0)
        path.write_bytes(saved)
    undone=run('rollback',applied['receipt'])
    assert undone['phase']=='reverted' and undone['verified']['failed']==2
    assert before==files()
    if bridge:
        review(binary,root,bridge,env,tools,goal,after,external=dict(passed=2,failed=2,total=4,
           paths=paths,symbols=['parse_uint','validate_max_attempts'],assertions=paths))
    case.update(reviewed=bool(bridge),bridge=sha(bridge) if bridge else None,after=after,restored=True,independent=23,unseen=False)
    print(json.dumps(case))
