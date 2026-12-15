#!/usr/bin/env python3.12
"""Exercise a real 0.5B compile repair and behavior change with extra tests after publication."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import tempfile
from environment import ROOT,tool_environment

GOAL=("Implement word_count by counting words separated by Unicode whitespace. "
      "Implement content_lines by counting only non-empty lines after trimming whitespace.")


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument('--runtime',required=True,type=Path)
    parser.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    parser.add_argument('--bridge',type=Path)
    opts=parser.parse_args()
    if not __debug__:
        raise RuntimeError('assertions required')
    os.umask(0o077)
    env,tools=tool_environment()
    model=opts.runtime.resolve(strict=True)
    program=opts.binary.resolve(strict=True)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-proj-') as folder:
        base=Path(folder)
        project=base/'sheet'
        (project/'src').mkdir(parents=True)
        (project/'tests').mkdir()
        (base/'home').mkdir()
        env.update(ORANGE_EXPORT_REPORT='1',HOME=str(base/'home'),ORANGE_CARGO=str(tools['cargo'].resolve()),
                   ORANGE_LLAMA_SERVER=str(model/'build/bin/llama-server'),
                   ORANGE_CODER_GGUF=str(model/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
        (project/'Cargo.toml').write_text('[package]\nname="sheet"\nversion="0.1.0"\nedition="2024"\n')
        (project/'src/lib.rs').write_text('mod lines;\nmod words;\npub use lines::content_lines;\npub use words::word_count;\n')
        (project/'src/words.rs').write_text('pub fn word_count(text: &str) -> usize { text.split_whitespace() }\n')
        (project/'src/lines.rs').write_text('pub fn content_lines(text: &str) -> usize { text.lines().count() }\n')
        (project/'tests/counts.rs').write_text(r'''use sheet::{word_count,content_lines};
#[test]
fn split_words() {
    assert_eq!(word_count(" one   two\tthree"),3);
    assert_eq!(word_count(""),0);
}
#[test]
fn blank_lines() {
    assert_eq!(content_lines("a\n  \nb\n"),2);
    assert_eq!(content_lines(" \n\t"),0);
}
#[test]
fn non_ascii() {
    assert_eq!(content_lines("苹果\n橙子"),2);
    assert_eq!(word_count("A\u{3000}B"),2);
}
''')
        subprocess.run([env['ORANGE_CARGO'],'generate-lockfile','--offline'],env=env,check=True,cwd=project)
        def hashes():
            return {str(f.relative_to(project)):hashlib.sha256(f.read_bytes()).hexdigest()
                    for f in project.rglob('*') if f.is_file() and f.name!='orange-project.json'}
        def call(action,*args,at=project,expected=0):
            child=subprocess.run([program,action,at,*args],input=GOAL+'\n',env=env,cwd=base,
                                 capture_output=True,text=True,timeout=415)
            if child.returncode!=expected:
                raise RuntimeError(f'{action} unexpected exit {child.returncode}\n{child.stderr[-1200:]}\n{child.stdout[:1100]}')
            return json.loads((at/'orange-project.json').read_bytes())
        before=hashes()
        checked=call('check',expected=1)
        assert checked['version']==3 and 'E0308' in checked['baseline']['diagnostics'] and not checked['receipt']
        proposal=call('code')
        assert proposal['version']==3 and proposal['phase']=='proposed' and proposal['files']==before==hashes()
        print(proposal['diff'],flush=True)
        steps=proposal['coding']['steps']
        assert any(v['state']=='compiled' for v in steps)
        assert any(v['method']=='model' and v['state'] in ('compiled','improved','verified') for v in steps)
        assert proposal['verified']['passed']==3 and proposal['verified']['failed']==0
        assert proposal['diff'].count('diff --git')==2
        if opts.bridge:
            ui_env,ui=tool_environment()
            ui_env.update(ORANGE_COMPILER_ROOT=str(base),ORANGE_COMPILER_BRIDGE=str(opts.bridge.resolve(strict=True)))
            subprocess.run([ui['flutter'],'--suppress-analytics','--no-version-check','test','--no-pub','--reporter',
                            'expanded','acceptance/compiler_report_test.dart'],cwd=ROOT/'apps/desktop',env=ui_env,check=True,timeout=180)
        applied=call('apply',proposal['receipt'])
        assert applied['verified']['passed']==3 and applied['verified']['failed']==0
        assert set(k for k,v in hashes().items() if before[k]!=v)=={'src/lines.rs','src/words.rs'}
        blind=base/'blind'
        shutil.copytree(project,blind)
        rng=random.Random(319672)
        checks=['use sheet::{word_count,content_lines};','#[test] fn more_examples(){']
        for _ in range(60):
            text=''.join(rng.choice(['a','b',' ', '\t','\n','\r\n','\u3000','葡萄','🍊']) for _ in range(rng.randrange(55)))
            literal=json.dumps(text,ensure_ascii=False)
            checks.append(f'assert_eq!(word_count({literal}),{len(text.split())});')
            lines=sum(bool(line.strip()) for line in text.split('\n'))
            checks.append(f'assert_eq!(content_lines({literal}),{lines});')
        (blind/'tests/extra.rs').write_text('\n'.join(checks+['}']))
        extra=call('check',at=blind)
        assert extra['baseline']['passed']==4 and extra['baseline']['failed']==0
        reverted=call('rollback',applied['receipt'])
        assert reverted['verified']==checked['baseline'] and before==hashes()
        print(json.dumps(dict(compile='E0308',steps=steps,passed=3,unseen_assertions=120,
                              original_restored=True,desktop_report=bool(opts.bridge)),ensure_ascii=False))


if __name__=='__main__':
    main()
