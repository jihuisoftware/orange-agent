"""Generalization probe: the two same-named byte-size parsers in Quinn.

Only the parser bodies are transcribed into temporary modules, with the original
license. No project build script, package download or network code is executed.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from environment import ROOT,tool_environment

UPSTREAM='2c5750139fa09aab588bf0f939c83f521d658baf'
GOAL='请让parse_byte_size在解析前去掉数字两端的空白，数字与单位之间允许空格。保留原有单位和无效输入的错误。'
MODULES=('bench','perf')
SPEC=r'''
#[cfg(test)]
mod tests {
    use super::parse_byte_size;
    #[test]
    fn formats() {
        assert_eq!(parse_byte_size("1023").unwrap(), 1023);
        assert_eq!(parse_byte_size(" 17M ").unwrap(), 17 * 1024 * 1024);
        assert!(parse_byte_size("1.3").is_err());
    }
    #[test]
    fn spaced() {
        assert_eq!(parse_byte_size("5 k").unwrap(), 5120);
        assert_eq!(parse_byte_size("20 M").unwrap(), 20 * 1024 * 1024);
    }
}
'''
BLIND=r'''
#[test]
fn other_inputs() {
    for value in [0_u64, 11, 513] {
        for (suffix,shift) in [("",0),("k",10),("M",20),("G",30),("T",40)] {
            for gap in ["","\t","\u{3000} "] {
                assert_eq!(parse_byte_size(&format!("  {value}{gap}{suffix} ")).unwrap(),value << shift);
            }
        }
    }
    for bad in ["", " ", "1 2", "M", "-4 k", "2m", "77K", "4 kB"] {
        assert!(parse_byte_size(bad).is_err());
    }
}
'''


def setup(checkout,project):
    def read(path):
        return subprocess.check_output(['git','-C',checkout,'show',UPSTREAM+':'+path])
    src=project/'src'
    src.mkdir(parents=True)
    (project/'LICENSE-MIT').write_bytes(read('LICENSE-MIT'))
    (project/'Cargo.toml').write_text('[package]\nname="sizes"\nversion="0.1.0"\nedition="2024"\n')
    (project/'Cargo.lock').write_text('version = 4\n\n[[package]]\nname = "sizes"\nversion = "0.1.0"\n')
    (src/'lib.rs').write_text('mod bench;\nmod perf;\n')
    hashes={}
    for name in MODULES:
        path=name+'/src/lib.rs'
        text=read(path)
        hashes[path]=hashlib.sha256(text).hexdigest()
        start=b'fn parse_byte_size(s: &str) -> Result<u64, ParseIntError> {'
        assert text.count(start)==1
        begin=text.rindex(b'\n',0,text.index(start))+1
        end=text.index(b'\n}',begin)+2
        (src/(name+'.rs')).write_bytes(b'use std::{num::ParseIntError,str::FromStr};\n'+text[begin:end]+SPEC.encode())
    return hashes


def run(args,tmp):
    project=tmp/'copy'
    origins=setup(args.checkout.resolve(strict=True),project)
    runtime=args.runtime.resolve(strict=True)
    env,tools=tool_environment()
    (tmp/'home').mkdir()
    env.update(HOME=str(tmp/'home'),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    exe=args.binary.resolve(strict=True)
    def files():
        return {p.relative_to(project).as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
                for p in project.rglob('*') if p.is_file() and p.name!='orange-project.json'}
    def call(action,*values,at=project,denied=False):
        child=subprocess.run([exe,action,at,*values],input=GOAL+'\n',cwd=tmp,env=env,
                             capture_output=True,text=True,timeout=410)
        if denied:
            assert child.returncode==2,action
            return
        if child.returncode:
            print(child.stderr[-500:],flush=True)
            raise RuntimeError(f'{action}: {child.returncode} '+child.stdout[:800])
        return json.loads((at/'orange-project.json').read_bytes())
    before=files()
    proposal=call('code')
    assert files()==before and proposal['phase']=='proposed'
    assert (proposal['baseline']['passed'],proposal['baseline']['failed'])==(2,2)
    assert proposal['verified']['passed']==4 and proposal['verified']['failed']==0
    steps=proposal['coding']['steps']
    paths={'src/'+k+'.rs' for k in MODULES}
    assert {s['path'] for s in steps if s['state'] in ('improved','verified')}==paths
    assert all(s['symbol']=='parse_byte_size' and s['method'].startswith('model') for s in steps)
    call('apply','0'*64,denied=True)
    assert files()==before
    applied=call('apply',proposal['receipt'])
    assert applied['phase']=='applied' and applied['verified']['passed']==4
    call('apply',proposal['receipt'],denied=True)
    after=files()
    assert after.keys()==before.keys() and {p for p in after if after[p]!=before[p]}==paths
    trial=tmp/'independent'
    shutil.copytree(project,trial,ignore=shutil.ignore_patterns('orange-project.json'))
    for path in paths:
        with (trial/path).open('a') as f:f.write(BLIND)
    check=call('check',at=trial)
    assert check['baseline']['passed']==6 and check['baseline']['failed']==0
    undo=call('rollback',applied['receipt'])
    assert undo['phase']=='reverted' and undo['verified']['failed']==2 and files()==before
    print(json.dumps(dict(quinn=UPSTREAM,originals=origins,steps=steps,blind=106,
                          tests=6,applied=True,replay_denied=True,restored=True)),flush=True)


if __name__=='__main__':
    if not __debug__: raise RuntimeError('assertions required')
    os.umask(0o077)
    p=argparse.ArgumentParser()
    p.add_argument('--checkout',required=True,type=Path)
    p.add_argument('--runtime',required=True,type=Path)
    p.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    with tempfile.TemporaryDirectory(prefix='oa-size-',dir='/private/tmp') as path:
        run(p.parse_args(),Path(path))
