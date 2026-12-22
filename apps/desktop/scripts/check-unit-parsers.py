"""Two extracted, unmodified Goose parser implementations in an offline Rust library.

The full Goose service is never built or contacted. Additional checks are inserted
only in a separate copy after publication to the disposable approval fixture.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

from environment import tool_environment
from project_review_case import review

REV='cfb67d72f6129ba3c9f68d4c225d8dfcaba18a87'
TASK="Allow surrounding whitespace on numeric line counts and numeric retry delays. Trim leading and trailing whitespace before parsing integers. Preserve existing validation, date handling and the maximum delay."
ADDED={
'streaming_buffer.rs':r'''
#[test]
fn pasted_limit() {
    assert_eq!(parse_positive_lines("  85 "), Some(85));
    assert_eq!(parse_positive_lines("\t19\n"), Some(19));
    assert_eq!(parse_positive_lines("  0  "), None);
    assert_eq!(parse_positive_lines("3 4"), None);
}
''',
'http_status.rs':r'''
#[test]
fn pasted_delay() {
    assert_eq!(parse_retry_after_header(" 18\t"), Some(Duration::from_secs(18)));
    assert_eq!(parse_retry_after_header(" 5000 "), Some(Duration::from_secs(3600)));
    assert_eq!(parse_retry_after_header(" 199e9 "), None);
}
'''}
PIN={
    'Cargo.toml':'66a7620321cb72348fd766900fd82bcc2de3a48cd9d9067cdba9ab3b8c3913c2',
    'Cargo.lock':'9c7139b2bb07de48aaa579ecd005de7c5c18e9efb64041116f135ed80774bf09',
    'LICENSE':'44459b86c2e96fdbfd8a6b5c33d30d4b04b5293fcb2ec96fe4dcc4e0f90b8962',
    'src/lib.rs':'351ae8cb618e213c524a2d7bdcd5443619d019831f31a50fa242c6d49ea28385',
    'src/streaming_buffer.rs':'8a112216a5e85d6bc3db118403953fd86d056a4d10985423036ed52e252c1c7e',
    'src/http_status.rs':'8cf48ec2cc037d725220505d0fa9a8450ab190b24a4ab4785cd99d88ad95968d',
}


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def files(root):
    return {f.relative_to(root).as_posix():sha(f) for f in root.rglob('*')
            if f.is_file() and f.name!='orange-project.json'}


def prepare(repo,p):
    def git(name):return subprocess.check_output(['git','-C',repo,'show',REV+':'+name])
    def fn(source,name):
        start=source.index('fn '+name+'(')
        end=source.index('\n}',start)
        return source[start:end+2]+'\n'
    p.mkdir()
    (p/'src').mkdir()
    (p/'LICENSE').write_bytes(git('LICENSE'))
    (p/'Cargo.toml').write_text("""[package]
name = "settings"
edition = "2021"
version = "0.1.0"

[dependencies]
chrono = { version = "=0.4.45", default-features = false, features = ["std"] }
""")
    (p/'src/lib.rs').write_text('mod streaming_buffer;\nmod http_status;\n')
    cli=git('crates/goose-cli/src/session/streaming_buffer.rs').decode()
    retry=git('crates/goose-providers/src/http_status.rs').decode()
    public=fn(cli,'parse_positive_lines')
    positive_test=cli[cli.index('    #[test]\n    fn parse_positive_lines_rejects_invalid_inputs()'):]
    positive_test=positive_test[:positive_test.index('\n    }')+6]
    (p/'src/streaming_buffer.rs').write_text(public+'\n#[cfg(test)]\nmod tests {\n    use super::*;\n'+positive_test+'\n}\n')
    deps='use std::time::{Duration, SystemTime};\n'+next(l for l in retry.splitlines() if l.startswith('use chrono::'))+'\n'+next(l for l in retry.splitlines() if l.startswith('const MAX_RETRY_AFTER_SECS:'))+'\n'
    (p/'src/http_status.rs').write_text(deps+'\n'.join(fn(retry,n) for n in ['duration_from_finite_secs','parse_retry_after_header','parse_http_date'])+r'''
#[test]
fn existing_formats() {
    assert_eq!(parse_retry_after_header("0"), Some(Duration::ZERO));
    assert_eq!(parse_retry_after_header("50"), Some(Duration::from_secs(50)));
    assert_eq!(parse_retry_after_header("5000"), Some(Duration::from_secs(3600)));
    assert_eq!(parse_retry_after_header("Sun, 06 Nov 1994 08:49:37 GMT"), Some(Duration::ZERO));
    assert_eq!(parse_retry_after_header("1.2"), None);
}
''')

    shutil.copyfile(Path(__file__).parent/'project_cases/goose-parsers.lock',p/'Cargo.lock')

    for item,name in [('streaming_buffer.rs','parse_positive_lines'),('http_status.rs','parse_retry_after_header')]:
        body=(p/'src'/item).read_text()
        assert fn(cli if item.startswith('streaming') else retry,name) in body
        assert hashlib.sha256((body+ADDED[item]).encode()).hexdigest()==PIN['src/'+item]
    for name in ('Cargo.toml','Cargo.lock','LICENSE','src/lib.rs'):
        assert sha(p/name)==PIN[name]


def independent(root):
    tests={'streaming_buffer.rs':[],'http_status.rs':[]}
    def add(name,expr):
        rows=tests[name]
        rows.append('#[test] fn unseen_'+str(len(rows))+'(){assert_eq!('+expr+');}')
    for left,right in [('', ''),(' ',''),('','\t'),('\n','\r\n'),('\u3000','\u2003')]:
        for value in ['0','1','007','3599','3600','3601','4294967297','18446744073709551615',
                      '18446744073709551616','','3.5','-1','3 0','5ms','1e2']:
            n=int(value) if value.isdecimal() and int(value)<2**64 else None
            quoted=json.dumps(left+value+right,ensure_ascii=False)
            lines=f'Some({n}usize)' if n else 'None'
            delay=f'Some(Duration::from_secs({min(n,3600)}))' if n is not None else 'None'
            add('streaming_buffer.rs',f'parse_positive_lines({quoted}),{lines}')
            add('http_status.rs',f'parse_retry_after_header({quoted}),{delay}')
        for date in ['Sun, 06 Nov 1994 08:49:37 GMT','Sunday, 06-Nov-94 08:49:37 GMT','Sun Nov  6 08:49:37 1994']:
            quoted=json.dumps(left+date+right,ensure_ascii=False)
            add('http_status.rs',f'parse_retry_after_header({quoted}),Some(Duration::ZERO)')
    for name,rows in tests.items():
        with (root/'src'/name).open('a') as f:
            f.write('\n'+'\n'.join(rows)+'\n')
    return sum(map(len,tests.values()))


def run(args,base):
    root=base/'library'
    prepare(args.repo.resolve(strict=True),root)
    env,tools=tool_environment()
    runtime=args.runtime.resolve(strict=True)
    binary=args.binary.resolve(strict=True)
    home=base/'home'
    home.mkdir(mode=0o700)
    env.update(HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_CRATE_DIR=str(args.archives.resolve(strict=True)),
               ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    def call(action,*values,project=root,expected=0):
        r=subprocess.run([binary,action,project,*values],cwd=base,input=TASK+'\n',env=env,
                         text=True,capture_output=True,timeout=390)
        if r.returncode!=expected:
            print(r.stdout[-1150:],r.stderr[-400:],flush=True)
            raise RuntimeError((action,r.returncode))
        if expected!=2:return json.loads((project/'orange-project.json').read_bytes())

    clean=files(root)
    before=call('check')['baseline']
    assert (before['passed'],before['failed'])==(2,0) and files(root)==clean
    for name,test in ADDED.items():
        with (root/'src'/name).open('a') as f:f.write(test)
    assert files(root)==PIN
    baseline=call('check',expected=1)['baseline']
    assert (baseline['passed'],baseline['failed'])==(2,2)
    proposal=call('code')
    assert proposal['phase']=='proposed' and files(root)==PIN
    assert (proposal['verified']['passed'],proposal['verified']['failed'])==(4,0)
    trace=proposal['coding']
    steps=trace['steps']
    assert trace['goal']==TASK and all(t['method']=='model_text' and t['symbol'] not in TASK and t['path'] not in TASK for t in steps)
    useful=[t for t in steps if t['state'] in ('improved','verified')]
    assert [t['passed'] for t in useful]==[3,4] and useful[-1]['state']=='verified'
    symbols=sorted({t['symbol'] for t in useful})
    assert symbols==['parse_positive_lines','parse_retry_after_header']
    print('UNIT_PARSERS initial=2 failed=2 replanned=3,4',flush=True)
    call('apply','0'*64,expected=2)
    assert files(root)==PIN
    other=root/'src/lib.rs'
    data=other.read_bytes()
    other.write_bytes(data+b'\n// local edit\n')
    drift=files(root)
    call('apply',proposal['receipt'],expected=2)
    assert files(root)==drift
    other.write_bytes(data)
    original={name:(root/'src'/name).read_text() for name in ADDED}
    applied=call('apply',proposal['receipt'])
    assert applied['phase']=='applied'
    after=files(root)
    paths=sorted(k for k in PIN if PIN[k]!=after[k])
    assert PIN.keys()==after.keys() and paths==['src/http_status.rs','src/streaming_buffer.rs']
    for name,body in original.items():
        assert body.count('value.parse::<')==1
        assert (root/'src'/name).read_text()==body.replace('value.parse::<','value.trim().parse::<')
    call('apply',proposal['receipt'],expected=2)
    assert files(root)==after
    oracle=base/'independent'
    shutil.copytree(root,oracle,ignore=shutil.ignore_patterns('orange-project.json'))
    count=independent(oracle)
    assert count==165
    check=call('check',project=oracle)['baseline']
    assert (check['passed'],check['failed'])==(4+count,0)
    undone=call('rollback',applied['receipt'])
    assert undone['phase']=='reverted' and undone['verified']['failed']==2 and files(root)==PIN
    print('UNIT_REVIEW unseen=165 staleDenied=true replayDenied=true restored=true',flush=True)
    if args.bridge:
        review(binary,root,args.bridge,env,tools,TASK,after,external=dict(
            passed=2,failed=2,total=4,paths=paths,symbols=symbols,assertions=paths))
    print(json.dumps(dict(repo='aaif-goose/goose',revision=REV,goal=TASK,runner=sha(binary),
        bridge=sha(args.bridge) if args.bridge else None,model=trace['model_sha256'],steps=steps,
        before=PIN,after=after,baseline=2,reproductions=2,passing=4,independent=count,
        stale_denied=True,replay_denied=True,wrong_approval_denied=True,rolled_back=True,
        source_scope='original functions in two isolated modules',unseen=False),ensure_ascii=False))


if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    for name in ('binary','repo','runtime','archives'):parser.add_argument('--'+name,type=Path,required=True)
    parser.add_argument('--bridge',type=Path)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-units-') as folder:
        run(parser.parse_args(),Path(folder))
