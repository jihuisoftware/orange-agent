"""Offline end-to-end check on the full packaged version_check 0.9.5 sources.

Uses the original manifest (Cargo.toml.orig), generated one-package lock and all
upstream src files unmodified. The release omits historical static data, so
upstream's compatibility test returns early as documented in the crate.
Additional tests exercise the public API through aliases. No crate source or
user project is changed in place.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import tomllib

from environment import APP, ROOT, tool_environment

VERSION = '0.9.5'
DIGEST = '0b928f33d975fc6ad9f86c8f283853ad26bdd5b10b7f1542aa2fa15e2289105a'
REVISION = 'd77ef9f27cc336719b2d839d09ee6635dd22f758'
GOAL = '版本号和日期的解析入口都要忽略输入首尾空白，包括制表符和全角空格。保留内部空格、无效格式的错误处理和现有发布通道行为。'
DIRECTIONAL = 'Trim trailing whitespace in Date::parse. Trim leading whitespace in Version::parse. Preserve field rules and channel behavior.'
ONE_SIDE = r'''
extern crate version_check;
use version_check::{Date, Version};
#[test]
fn calendar_end() {
    assert_eq!(Date::parse("2022-04-02\t"), Some(Date::from_ymd(2022,4,2)));
}
#[test]
fn version_start() {
    assert_eq!(Version::parse(" 1.45.9"), Some(Version::from_mmp(1,45,9)));
}
#[test]
fn calendar_start() {
    assert!(Date::parse(" 2022-04-02").is_none());
}
#[test]
fn version_end() {
    assert!(Version::parse("1.45.9 ").is_none());
}
'''
ONE_SIDE_HOLDOUT = r'''
extern crate version_check;
use version_check::{Date, Version};
#[test]
fn padded_date() {
    for p in &[" ", "\t", "\r\n", "\u{3000}", "\u{2003}"] {
        for d in 1..=14 {
            assert_eq!(Date::parse(&format!("2001-06-{}{}",d,p)), Some(Date::from_ymd(2001,6,d)));
            assert!(Date::parse(&format!("{}2001-06-{}",p,d)).is_none());
        }
    }
}
#[test]
fn padded_version() {
    for p in &[" ", "\t", "\r\n", "\u{3000}", "\u{2003}"] {
        for n in 0..14 {
            assert_eq!(Version::parse(&format!("{}1.{}.0",p,n)),Some(Version::from_mmp(1,n,0)));
            assert!(Version::parse(&format!("1.{}.0{}",n,p)).is_none());
        }
    }
}
#[test]
fn bad_separators() {
    assert!(Date::parse("2020- 01-01 ").is_none());
    assert!(Version::parse("\t1. 9.0").is_none());
}
'''
CHECKS = r'''
extern crate version_check;
use version_check::{Version as Release, Date as Calendar, Channel};

#[test]
fn surrounding_date() {
    assert_eq!(Calendar::parse(" 2024-11-03\t"), Some(Calendar::from_ymd(2024, 11, 3)));
}
#[test]
fn surrounding_version() {
    assert_eq!(Release::parse("\u{3000}1.85.2 "), Some(Release::from_mmp(1,85,2)));
}
#[test]
fn inside_is_invalid() {
    assert!(Calendar::parse("2001- 2-3").is_none());
    assert!(Release::parse("1. 3").is_none());
}
#[test]
fn channel_unchanged() {
    assert!(Channel::parse("1.85.2-nightly").unwrap().is_nightly());
}
'''
HOLDOUT = r'''
extern crate version_check;
use version_check::{Version, Date};
#[test]
fn valid_with_padding() {
    for left in &["", "\t", "\n ", "\u{2003}", "\u{3000}"] {
        for right in &["", "\r", "\n\t", "\u{a0}"] {
            for &(major, minor, patch) in &[(1,0,0), (0,9,5), (2025,12,31), (65535,1,1)] {
                let dotted = format!("{}{}.{}.{}{}",left,major,minor,patch,right);
                assert_eq!(Version::parse(&dotted),Some(Version::from_mmp(major,minor,patch)));
            }
            for &(y,m,d) in &[(2020,2,29),(1970,1,1),(2040,12,31)] {
                let ymd = format!("{}{:04}-{:02}-{:02}{}",left,y,m,d,right);
                assert_eq!(Date::parse(&ymd),Some(Date::from_ymd(y,m,d)));
            }
        }
    }
}
#[test]
fn invalid_stays_invalid() {
    for value in &["", ".", "1.2.3.4", "1.2.70000", "3 .5", "5.0. 6", "1\t.9.1", "word"] {
        assert!(Version::parse(&format!(" {} ",value)).is_none());
    }
    for value in &["", "2024", "2024-12-0", "2024-13-01", "2024-01-32", "2024-3-1-1", "2024-01- 1","2024 -1-1"] {
        assert!(Date::parse(&format!("\t{}\n",value)).is_none());
    }
}
#[test]
fn version_suffix_and_short_forms() {
    for v in &["\t1.2-nightly ", " 1.2.0-beta ", "  1.2"] {
        assert_eq!(Version::parse(v), Some(Version::from_mmp(1,2,0)));
    }
}
'''


INDIRECT = r'''
extern crate version_check;
use version_check::metadata::{calendar as day, release as number};
fn valid_day(s: &str) -> bool { day(s) }
fn valid_release(s: &str) -> bool { number(s) }
#[test] fn date_field() { assert!(valid_day(" 2024-11-03\t")); }
#[test] fn version_field() { assert!(valid_release("\u{3000}1.85.2 ")); }
#[test] fn invalid() { assert!(!valid_day("2001- 2-3") && !valid_release("1. 3")); }
#[test] fn original() { assert!(valid_day("2024-11-03") && valid_release("1.85.2")); }
'''


def add_facade(project, *, bindings=False):
    """Add a consumer layer only in the disposable crate copy."""
    src = project/'src'
    with (src/'lib.rs').open('a') as lib:
        lib.write('\npub mod metadata;\n')
    (src/'metadata.rs').write_text('''
mod date_field;
mod version_field;
use self::date_field::check as read_day;
pub fn calendar(s: &str) -> bool { read_day(s) }
pub fn release(s: &str) -> bool { version_field::check(s) }
''')
    if bindings:
        # Keep parser code and tests constant. Only the forwarding code in
        # the consumer changes, with a distinct local alias on each route.
        path = src/'metadata.rs'
        text = path.read_text()
        assert text.count('{ read_day(s) }') == text.count('{ version_field::check(s) }') == 1
        path.write_text(text.replace('{ read_day(s) }',
            '{ let raw = s; let value = raw; let accepted = read_day(value); accepted }')
            .replace('{ version_field::check(s) }',
            '{ let input = s; return version_field::check(input); }'))
    (src/'metadata').mkdir()
    for name, typ in [('date','Date'), ('version','Version')]:
        (src/'metadata'/(name+'_field.rs')).write_text(
            f'use crate::{typ} as Field;\npub fn check(s: &str) -> bool {{ Field::parse(s).is_some() }}\n')


def setup(archive, root, checks):
    data = tomllib.loads((ROOT/'Cargo.lock').read_text())
    pin, = [p for p in data['package'] if p['name']=='version_check' and p['version']==VERSION]
    assert pin['checksum']==DIGEST and not archive.is_symlink()
    assert hashlib.sha256(archive.read_bytes()).hexdigest()==DIGEST
    root.mkdir()
    (root/'src').mkdir()
    (root/'tests').mkdir()
    prefix = 'version_check-'+VERSION+'/'
    with tarfile.open(archive) as crate:
        def read(name):
            m = crate.getmember(prefix+name)
            assert m.isfile() and 0 < m.size < 131072
            return crate.extractfile(m).read()
        assert json.loads(read('.cargo_vcs_info.json'))['git']['sha1']==REVISION
        files = {m.name.removeprefix(prefix) for m in crate if m.name.endswith('.rs')}
        assert files == {'src/lib.rs','src/date.rs','src/version.rs','src/channel.rs'}
        for path in sorted(files|{'LICENSE-MIT','LICENSE-APACHE','README.md'}):
            (root/path).write_bytes(read(path))
        (root/'Cargo.toml').write_bytes(read('Cargo.toml.orig'))
    (root/'Cargo.lock').write_text('version = 4\n\n[[package]]\nname = "version_check"\nversion = "0.9.5"\n')
    (root/'tests/padded.rs').write_text(checks)


def review(exe, project, bridge, env, tools, goal, after):
    """Run the real desktop panel and launcher with a fresh private copy."""
    with tempfile.TemporaryDirectory(prefix='oa-desk-case-',dir='/private/tmp') as tmp:
        base=Path(tmp)
        kit=base/'tool'
        kit.mkdir()
        (base/'home').mkdir()
        source=exe.parent
        subprocess.run(['shasum','-a','256','-c','SHA256SUMS'],cwd=source,
                       stdout=subprocess.DEVNULL,check=True)
        for name in ('orange-project','Orange-Project.command','PROGRAMS.sha256'):
            shutil.copy2(source/name,kit/name)
        for name in ('archives','bin'):
            shutil.copytree(source/name,kit/name)
        shutil.copytree(project,kit/'application',ignore=shutil.ignore_patterns('orange-project.json'))
        ui,_=tool_environment()
        ui.pop('ORANGE_EXPORT_REPORT',None)
        ui.update(OA_DESK_ROOT=str(base),OA_DESK_BRIDGE=str(bridge.resolve(strict=True)),
                  OA_REPLAN_TASK=goal,OA_REPLAN_LANGUAGE='method-inputs',
                  ORANGE_CARGO=env['ORANGE_CARGO'],ORANGE_CRATE_DIR=str(kit/'archives'),
                  ORANGE_CODER_GGUF=env['ORANGE_CODER_GGUF'],ORANGE_LLAMA_SERVER=env['ORANGE_LLAMA_SERVER'])
        subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                        '--reporter','expanded','acceptance/project_desk_test.dart',
                        '--name','Rust associated methods on the published parser crate'],
                       cwd=APP,env=ui,timeout=420,check=True)
        actual=base/'verified'
        assert actual.is_dir()
        assert {p.relative_to(actual).as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
                for p in actual.rglob('*') if p.is_file()}==after
        assert not (kit/'application/orange-project.json').exists()


def run(args, folder):
    project = folder/'inputs'
    indirect = args.indirect or args.bindings
    setup(args.crate,project,INDIRECT if indirect else ONE_SIDE if args.directional else CHECKS)
    if indirect:
        add_facade(project, bindings=args.bindings)
    goal = DIRECTIONAL if args.directional else GOAL
    runtime = args.runtime.resolve(strict=True)
    exe = args.binary.resolve(strict=True)
    env, tools = tool_environment()
    (folder/'home').mkdir()
    env.update(HOME=str(folder/'home'),ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_EXPORT_REPORT='1',
               ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))

    def snapshot():
        return {p.relative_to(project).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in project.rglob('*') if p.is_file() and p.name!='orange-project.json'}

    def call(action, *values, root=project, expected=0):
        r = subprocess.run([exe,action,root,*values],cwd=folder,env=env,input=goal+'\n',
                           text=True,capture_output=True,timeout=420)
        if r.returncode!=expected:
            print(r.stdout[-680:],r.stderr[-580:],flush=True)
            if (root/'orange-project.json').exists():
                doc=json.loads((root/'orange-project.json').read_bytes())
                print('pass/fail',doc['baseline']['passed'],doc['baseline']['failed'],
                      (doc.get('coding') or {}).get('steps',[]),flush=True)
            raise RuntimeError((action,r.returncode))
        if expected!=2:
            return json.loads((root/'orange-project.json').read_bytes())

    before=snapshot()
    base=call('check', expected=1)
    print('UPSTREAM',base['baseline']['passed'],base['baseline']['failed'],flush=True)
    assert (base['baseline']['passed'],base['baseline']['failed'])==(12,2)
    proposal=call('code')
    assert proposal['phase']=='proposed' and before==snapshot()
    assert proposal['verified']['passed']==14 and not proposal['verified']['failed']
    trace=proposal['coding']['steps']
    assert proposal['coding']['goal']==goal
    changes={'src/date.rs','src/version.rs'}
    print(json.dumps(trace),flush=True)
    assert {s['path'] for s in trace if s['state'] in ('improved','verified')}==changes
    assert all(s['symbol']=='parse' and s['path'] in changes and s['method']=='model_text' for s in trace)
    assert [(s['state'],s['passed']) for s in trace if s['state'] in ('improved','verified')]==[
        ('improved',13),('verified',14)]
    call('apply','0'*64,expected=2)
    assert snapshot()==before
    neighbor=project/'src/channel.rs'
    untouched=neighbor.read_bytes()
    neighbor.write_bytes(untouched+b'\n// independent change\n')
    drift=snapshot()
    call('apply',proposal['receipt'],expected=2)
    assert snapshot()==drift
    neighbor.write_bytes(untouched)
    applied=call('apply',proposal['receipt'])
    assert applied['phase']=='applied' and applied['verified']['passed']==14
    after=snapshot()
    assert before.keys()==after.keys() and {p for p in before if before[p]!=after[p]}==changes
    for name in ('version','date'):
        method=('trim_start' if name=='version' else 'trim_end') if args.directional else 'trim'
        with tarfile.open(args.crate) as crate:
            source=crate.extractfile('version_check-'+VERSION+'/src/'+name+'.rs').read().decode()
        expected=source.replace(name+'.split(',name+'.'+method+'().split(',1)
        assert expected!=source and (project/'src'/(name+'.rs')).read_text()==expected
    call('apply',proposal['receipt'],expected=2)
    assert snapshot()==after
    extra=folder/'independent'
    shutil.copytree(project,extra,ignore=shutil.ignore_patterns('orange-project.json'))
    (extra/'tests/held_out.rs').write_text(ONE_SIDE_HOLDOUT if args.directional else HOLDOUT)
    result=call('check',root=extra)
    assert (result['baseline']['passed'],result['baseline']['failed'])==(17,0)
    undo=call('rollback',applied['receipt'])
    assert undo['phase']=='reverted' and undo['verified']['failed']==2 and snapshot()==before
    if args.bridge:
        review(exe,project,args.bridge,env,tools,goal,after)
    print(json.dumps(dict(crate='version_check',version=VERSION,archive=DIGEST,revision=REVISION,
                          binary=hashlib.sha256(exe.read_bytes()).hexdigest(),model=proposal['coding']['model_sha256'],
                          sources=sorted(f for f in before if f.startswith('src/')),tests=14,
                          directional=args.directional,indirect=indirect,**({'bindings':True} if args.bindings else {}),held_out=282 if args.directional else 159,
                          independent_passed=result['baseline']['passed'], static_archive_included=False,
                          bridge=hashlib.sha256(args.bridge.read_bytes()).hexdigest() if args.bridge else None,
                          steps=trace,modified=sorted(changes),premature_writes=0,wrong_receipt_denied=True,
                          stale_denied=True,replay_denied=True,rollback_exact=True)),flush=True)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--directional',action='store_true')
    mode.add_argument('--bindings', action='store_true', help='Indirect case with named input and result bindings')
    mode.add_argument('--indirect',action='store_true',help='Route through test helpers and nested consumer modules')
    parser.add_argument('--bridge',type=Path,help='Also require identical proposals through the packaged desktop bridge')
    parser.add_argument('--crate',type=Path,required=True)
    parser.add_argument('--runtime',type=Path,required=True)
    parser.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    with tempfile.TemporaryDirectory(prefix='oa-inputs-',dir='/private/tmp') as tmp:
        run(parser.parse_args(),Path(tmp))
