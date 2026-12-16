"""Run a 0.5B desktop edit on a disposable application with pinned upstream crates."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import cargo_source_case as upstream
from environment import APP, ROOT, tool_environment

CHINESE='在 minutes 中先去掉解码后的数字两端的空白，继续拒绝重复参数和非法输入。在 cap_minutes 中将输入上限设为 u16::MAX，超过时封顶，较小的值保持不变。在 format_duration 中将毫秒数上限设为 i64::MAX，避免溢出，较小的值保持不变。'
GOAL=('In minutes, trim surrounding whitespace from the decoded value before parsing the number. '
      'Keep rejecting duplicate or invalid inputs. '
      'In cap_minutes, saturate the input at u16::MAX instead of wrapping and keep smaller inputs unchanged. '
      'In format_duration, saturate milliseconds at i64::MAX instead of wrapping and keep smaller inputs unchanged.')
WHITESPACE='''#[test]
fn padded_value() {
    assert_eq!(query::minutes("minutes=+17+"), Some(17));
    assert_eq!(query::minutes("minutes=%09%34%32%20"), Some(42));
    assert_eq!(query::minutes("minutes=1+7"), None);
    assert_eq!(query::minutes("minutes=+"), None);
}
'''
# Only installed in a new copy when the desk has already rolled back.
CLI=r'''#[test]
fn private_round_trip() {
    for n in [0u64,1,2,255,256,60001,65534,65535,65536,65537,100000,u32::MAX as u64,u64::MAX] {
        for gap in ["", "%09", "+%20"] {
            let q=format!("first=yes&minutes={gap}{n}{gap}&after=ok");
            let result=std::process::Command::new(env!("CARGO_BIN_EXE_orange-limit"))
                .arg(q).output().unwrap();
            assert!(result.status.success());
            assert_eq!(String::from_utf8(result.stdout).unwrap().trim(),n.min(65535).to_string());
        }
    }
}
'''
PARSER=r'''#[test]
fn private_query_cases(){
    for raw in ["", "source=3","minutes=", "minutes=+%09", "minutes=1%202", "minutes=-2",
        "minutes=18446744073709551616", "minutes=4&minutes=4", "minutes=+1&minutes=2",
        "Minutes=10","minutes=%00","minutes=abc"] {
        assert_eq!(query::minutes(raw),None);
    }
    for (raw,expected) in [("minutes=%2079%0a",79),("minutes=01",1),
        ("minutes=%E3%80%8034%E3%80%80",34),("minutes=18446744073709551615",u64::MAX)] {
        assert_eq!(query::minutes(raw),Some(expected));
    }
}
'''
CHANGED={'src/main.rs','query/src/lib.rs','utils/elapsed/src/lib.rs'}


def inventory(root):
    out={}
    for path in root.rglob('*'):
        assert not path.is_symlink()
        if path.is_file():
            out[path.relative_to(root).as_posix()]=hashlib.sha256(path.read_bytes()).hexdigest()
    return out


def materialize(root,checkout,application):
    upstream.materialize(checkout,root,application)
    (root/'utils/elapsed/tests').mkdir()
    (root/'utils/elapsed/tests/limits.rs').write_text(upstream.TEST)
    (root/'query/tests/whitespace.rs').write_text(WHITESPACE)


def check_held_out(base,folder,env,executable,before,*,platform_case=False):
    files=inventory(folder)
    assert files.keys()==before.keys()
    assert {name for name in files if files[name]!=before[name]}==CHANGED
    (folder/'tests/private_cli.rs').write_text(CLI)
    (folder/'query/tests/private_parser.rs').write_text(PARSER)
    # This also copies both new tests into a second isolated build and
    # adds 39 boundary checks to the original upstream timer crate.
    upstream.independent(folder,base,env,executable,application=False)
    proc=subprocess.run([executable,'check',base/'holdout'],cwd=base,
        env=dict(env,HOME=str(base/'independent-home')),capture_output=True,text=True,timeout=110)
    count=24 if platform_case else 23
    assert proc.returncode==0 and f'passed={count} failed=0' in proc.stdout,proc.stderr[-300:]
    for name in ('private_round_trip','private_query_cases','independent_integer_boundaries'):
        assert f'test {name} ... ok' in proc.stdout
    print(f'REPLAN_HOLDOUT cli=39 parser=16 elapsed=39 cases={count} failed=0',flush=True)


def exercise(opts,base):
    env,tools=tool_environment()
    kit=base/'tool'
    kit.mkdir()
    runtime=opts.runtime.resolve(strict=True)
    if opts.package:
        source=opts.package.resolve(strict=True)
        subprocess.run(['shasum','-a','256','-c','SHA256SUMS'],cwd=source,
                       stdout=subprocess.DEVNULL,check=True)
        for f in ('orange-project','Orange-Project.command','PROGRAMS.sha256'):
            shutil.copy2(source/f,kit/f)
        shutil.copytree(source/'bin',kit/'bin')
    else:
        source=opts.offline.resolve(strict=True)
        shutil.copy2(ROOT/'scripts/Orange-Project.command',kit)
        shutil.copy2(ROOT/'target/debug/examples/orange-project',kit)
    shutil.copytree(source/'archives',kit/'archives')
    root=kit/'application'
    application=(source/'application') if opts.package else ROOT/'examples/project-application'
    assert inventory(application)==inventory(ROOT/'examples/project-application')
    materialize(root,opts.checkout.resolve(strict=True),application)
    before=inventory(root)
    (base/'home').mkdir()
    env.pop('ORANGE_EXPORT_REPORT',None)
    env.update(OA_DESK_ROOT=str(base),OA_DESK_BRIDGE=str(opts.bridge.resolve(strict=True)),
        OA_REPLAN_TASK=CHINESE if opts.language=='zh' else GOAL,OA_REPLAN_LANGUAGE=opts.language,
        ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_CRATE_DIR=str(kit/'archives'),
        ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
        ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
        '--reporter','expanded','acceptance/project_desk_test.dart','--name','Rust project replans'],
        cwd=APP,env=env,check=True,timeout=420)
    assert inventory(root)==before
    check_held_out(base,base/'verified',env,kit/'orange-project',before)
    print(json.dumps(dict(upstream=upstream.REVISION,
        bridge=hashlib.sha256(opts.bridge.read_bytes()).hexdigest(),
        runner=hashlib.sha256((kit/'orange-project').read_bytes()).hexdigest(),
        original=before,restored=inventory(root)==before)),flush=True)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    p=argparse.ArgumentParser()
    p.add_argument('--runtime',type=Path,required=True)
    p.add_argument('--language',choices=['en','zh'],default='en')
    p.add_argument('--checkout',type=Path,required=True)
    p.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    sources=p.add_mutually_exclusive_group(required=True)
    sources.add_argument('--offline',type=Path)
    sources.add_argument('--package',type=Path)
    args=p.parse_args()
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-desk-case-') as d:
        exercise(args,Path(d))
