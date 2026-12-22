#!/usr/bin/env python3.12
"""Repair two injected faults in a disposable standalone copy of the locked Rust domain crate."""
from pathlib import Path
from environment import ROOT, tool_environment
import argparse
import json
import os
import shutil
import subprocess
import tempfile


def main():
    if not __debug__:
        raise RuntimeError('requires assertions')
    parser=argparse.ArgumentParser()
    parser.add_argument('--runtime',type=Path,required=True)
    parser.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    parser.add_argument('--compile-error',action='store_true')
    args=parser.parse_args()
    runtime=args.runtime.resolve(strict=True)
    runner=args.binary.resolve(strict=True)
    os.umask(0o077)
    env,tools=tool_environment()
    subprocess.run(['python3.12','-B',ROOT/'scripts/import-runtime.py','--verify'],check=True)
    lock=json.loads((ROOT/'config/runtime.lock.json').read_text())
    original=ROOT/lock['vendor_directory']/'crates/domain/src'
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-domain-') as tmp:
        base=Path(tmp)
        package=base/'domain'
        home=base/'home'
        home.mkdir()
        shutil.copytree(original,package/'src')
        # Resolve the workspace's metadata for a standalone, offline build.
        (package/'Cargo.toml').write_text('[package]\nname="orange-domain"\nversion="0.1.0"\nedition="2024"\n')
        (package/'tests').mkdir()
        (package/'tests/units.rs').write_text('''use orange_domain::{next_attempt, DomainError, PriceUnit};
#[test]
fn attempts() {
    assert_eq!(next_attempt(0), Ok(1));
    assert_eq!(next_attempt(2), Ok(3));
    assert_eq!(next_attempt(3), Err(DomainError::AttemptLimit));
    assert_eq!(next_attempt(4), Err(DomainError::AttemptLimit));
    assert_eq!(next_attempt(255), Err(DomainError::AttemptLimit));
}
#[test]
fn units() {
    assert_eq!(PriceUnit::InputTokens.denominator(), 1000);
    assert_eq!(PriceUnit::OutputTokens.denominator(), 1000);
    assert_eq!(PriceUnit::DecodedMilliseconds.denominator(), 60000);
    assert_eq!(PriceUnit::FixedImage.denominator(), 1);
}
''')
        env.update(HOME=str(home),ORANGE_EXPORT_REPORT='1',ORANGE_CARGO=str(tools['cargo'].resolve()),
                   ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
                   ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
        subprocess.run([env['ORANGE_CARGO'],'generate-lockfile','--offline'],check=True,cwd=package,env=env)
        task=('Fix next_attempt to reject current counts of three or more with DomainError::AttemptLimit. '
              'Fix PriceUnit denominator: a minute of decoded audio is 60000 milliseconds. Preserve all other cases.')
        def run(*args):
            p=subprocess.run([runner,args[0],package,*args[1:]],cwd=base,env=env,text=True,
                             input=task,capture_output=True,timeout=430)
            if p.returncode:
                raise RuntimeError(p.stderr[-1200:]+'\n'+p.stdout[:1600])
            return json.loads((package/'orange-project.json').read_text())
        before=run('check')
        assert before['baseline']['passed']>=9 and not before['baseline']['failed']
        first=('lib.rs','Ok(current_count + 1)','Ok(current_count + 1);') if args.compile_error else ('lib.rs','current_count >= 3','current_count >= 7')
        for name,old,new in [first,
                             ('price_units.rs','60_000','6_000')]:
            p=package/'src'/name
            text=p.read_text()
            assert text.count(old)==1
            p.write_text(text.replace(old,new))
        broken=run('code')
        assert broken['phase']=='proposed'
        if args.compile_error:
            assert broken['version']==3 and broken['baseline']['passed']==broken['baseline']['failed']==0
            assert 'E0308' in broken['baseline']['diagnostics']
            assert any(step['state']=='compiled' and step['path']=='src/lib.rs' for step in broken['coding']['steps'])
            assert broken['coding']['steps'][-1]['state']=='verified'
        else:
            assert broken['baseline']['failed']==3
        assert broken['diff'].count('diff --git ')==2
        applied=run('apply',broken['receipt'])
        assert applied['verified']['passed']==before['baseline']['passed']
        assert applied['verified']['failed']==0
        assert (package/'src/lib.rs').read_text().split('#[cfg(test)]',1)[1]==(original/'lib.rs').read_text().split('#[cfg(test)]',1)[1]
        assert (package/'src/identity.rs').read_bytes()==(original/'identity.rs').read_bytes()
        restored=run('rollback',applied['receipt'])
        assert restored['files']==broken['files']
        if args.compile_error:
            assert restored['verified']==broken['baseline']
            assert 'Ok(current_count + 1);' in (package/'src/lib.rs').read_text()
        else:
            assert restored['verified']['failed']==3
        print(json.dumps(dict(source=lock['origin_commit'],clean=before['baseline']['passed'],
            injected_failures=None if args.compile_error else 3,compiler_error=args.compile_error,verified=applied['verified']['passed'],steps=applied['coding']['steps'],
            restored=True,isolated_copy=True)))


if __name__=='__main__':
    main()
