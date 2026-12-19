"""Isolated Quinn CLI size parsers with the original bodies and module-local tests."""
import argparse
import hashlib
import json
import shutil
import subprocess
import tempfile
from pathlib import Path
from environment import tool_environment
from project_review_case import review
if not __debug__:raise RuntimeError('Assertions required')
parser=argparse.ArgumentParser(description=__doc__)
for key in ('repo','runtime','archives','binary','bridge'):
    parser.add_argument('--'+key,type=Path,required=key!='bridge')
args=parser.parse_args()
repo=args.repo.resolve(strict=True)
rev='2c5750139fa09aab588bf0f939c83f521d658baf'
goal='修复两种性能测试命令读取大容量参数时的乘法溢出。k、M、G、T 后缀按 1024 的幂换算，乘积超过上限时饱和到 u64::MAX。保留现有格式校验和空白处理。'
def git(name):return subprocess.check_output(['git','-C',repo,'show',rev+':'+name])
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
binary=args.binary.resolve(strict=True)
bridge=args.bridge.resolve(strict=True) if args.bridge else None
runtime=args.runtime.resolve(strict=True)
archive=args.archives.resolve(strict=True)
with tempfile.TemporaryDirectory() as tmp:
    base=Path(tmp)
    root=base/'sizes'
    src=root/'src'
    src.mkdir(parents=True)
    for name in ('LICENSE-MIT','LICENSE-APACHE'):(root/name).write_bytes(git(name))
    (root/'Cargo.toml').write_text('[package]\nname = "transfer-sizes"\nversion = "0.1.0"\nedition = "2021"\n')
    (root/'Cargo.lock').write_text('version = 4\n\n[[package]]\nname = "transfer-sizes"\nversion = "0.1.0"\n')
    (src/'lib.rs').write_text('mod bench;\nmod perf;\n')
    parsers={}
    for name in ['bench','perf']:
        text=git(name+'/src/lib.rs').decode()
        i=text.rindex('\n',0,text.index('fn parse_byte_size('))+1
        body=text[i:text.index('\n}',i)+2]
        parsers[name]=hashlib.sha256(body.encode()).hexdigest()
        (src/(name+'.rs')).write_text('use std::{num::ParseIntError,str::FromStr};\n'+body+'''
#[test]
fn ordinary_sizes() {
    assert_eq!(parse_byte_size(" 2M "),Ok(2097152));
    assert_eq!(parse_byte_size("0"),Ok(0));
    assert!(parse_byte_size("-2").is_err());
}
''')
    env,tools=tool_environment()
    home=base/'home'
    home.mkdir(mode=0o700)
    env.update(HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_CRATE_DIR=str(archive),ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    def files():return {p.relative_to(root).as_posix():sha(p) for p in sorted(root.rglob('*')) if p.is_file() and p.name!='orange-project.json'}
    def run(action,*args,project=root,expected=(0,)):
        r=subprocess.run([binary,action,project,*args],cwd=base,input=goal+'\n',env=env,text=True,capture_output=True,timeout=390)
        if r.returncode not in expected:raise RuntimeError(r.returncode,r.stdout[-650:],r.stderr[-290:])
        return json.loads((project/'orange-project.json').read_text())
    original=run('check')['baseline']
    assert original['passed']==2 and not original['failed']
    for name,token in [('bench','16777216T'),('perf','17179869184G')]:
        with (src/(name+'.rs')).open('a') as f:
            f.write('\n#[test]\nfn oversized_value() {\n    assert_eq!(parse_byte_size("'+token+'"),Ok(u64::MAX));\n}\n')
    before=files()
    failing=run('check',expected=(1,))['baseline']
    assert failing['failed']==failing['passed']==2
    report=run('code',expected=(0,1))
    assert before==files()
    case=dict(repo='quinn-rs/quinn',revision=rev,goal=goal,runner=sha(binary),parsers=parsers,before=before,phase=report['phase'],
              steps=report['coding']['steps'],model=report['coding']['model_sha256'],unchanged=True,initial=2,failed=2,reviewed=False)
    if report['phase']!='proposed':raise RuntimeError(case)
    assert [(s['method'],s['state'],s['passed']) for s in case['steps']]==[('model_guard','improved',3),('model_guard','verified',4)]
    assert all(s['symbol'] not in goal and s['path'] not in goal for s in case['steps'])
    texts={f.name:f.read_text() for f in src.glob('*.rs')}
    assert report['verified']['passed']==4 and report['verified']['failed']==0
    applied=run('apply',report['receipt'])
    after=files()
    paths=sorted(k for k in before if before[k]!=after[k])
    assert paths==['src/bench.rs','src/perf.rs']
    for filename in paths:
        edited=root/filename
        assert edited.read_text()==texts[edited.name].replace('u64::from_str(s)? * multiplier',
            '::core::primitive::u64::saturating_mul(u64::from_str(s)?, multiplier)')
    oracle=base/'independent'
    shutil.copytree(root,oracle,ignore=shutil.ignore_patterns('orange-project.json'))
    count=0
    for name in ('bench','perf'):
        with (oracle/'src'/(name+'.rs')).open('a') as f:
            f.write('\n#[test]\nfn independent(){\n')
            for i,scale in enumerate(['','k','M','G','T']):
                m=1024**i
                upper=2**64-1
                for x in sorted({0,1,upper//m-1,upper//m,min(upper,upper//m+1),upper}):
                    f.write('assert_eq!(parse_byte_size(" '+str(x)+scale+' "),Ok('+str(min(upper,x*m))+'));\n')
                    count+=1
            for bad in ['18446744073709551616','-1k','2g','3T1','M','NaN','1.5G']:
                f.write('assert!(parse_byte_size("'+bad+'").is_err());\n')
                count+=1
            f.write('}\n')
    result=run('check',project=oracle)['baseline']
    assert (result['passed'],result['failed'])==(6,0)
    assert count==70
    rollback=run('rollback',applied['receipt'])
    assert rollback['phase']=='reverted' and rollback['verified']['failed']==2
    assert before==files()
    if bridge:
        review(binary,root,bridge,env,tools,goal,after,external=dict(passed=2,failed=2,total=4,
           paths=paths,symbols=['parse_byte_size']))
    case.update(unseen=False,reviewed=bool(bridge),bridge=sha(bridge) if bridge else None,after=after,restored=True,independent=count)
    print(json.dumps(case,ensure_ascii=False))
