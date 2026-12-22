"""Use the compiled Mac helper, native bridge and real offline 0.5B model on private copies."""
import argparse
from pathlib import Path
import os
import runpy
from types import SimpleNamespace
import shutil
import subprocess
import tarfile
import tempfile
from environment import ROOT,tool_environment

def exercise(base,args):
    env,tools=tool_environment()
    if args.symbols:
        # Exercise the full tracked desktop checkout. Only this disposable copy
        # is authorized and changed for the stale reference assertion.
        with tempfile.TemporaryFile() as archive:
            subprocess.run(['git','-C',ROOT,'archive','HEAD'],check=True,stdout=archive)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as snapshot:
                snapshot.extractall(base/'repository',filter='data')
        repo=base/'repository'
        def seed(*argv):
            subprocess.run(['/usr/bin/git','-c','core.hooksPath=/dev/null','-c','core.fsmonitor=false',
                '-c','commit.gpgSign=false','-c','core.autocrlf=false',*argv],cwd=repo,check=True)
        seed('init','-q')
        seed('add','-f','--','apps/desktop/lib','crates/desktop-bridge/src')
        seed('commit','-qm','Local read-only index fixture')
        (base/'home').mkdir()
        helper=(args.package or ROOT/'target/debug/examples')/'orange-project'
        env.update(OA_DESK_ROOT=str(base),OA_DESK_BRIDGE=str(args.bridge.resolve(strict=True)),
                   OA_SYMBOL_TEST='1', OA_SYMBOL_HELPER=str(helper.resolve(strict=True)))
        subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                        '--reporter','expanded','acceptance/project_desk_test.dart','--name','cross-language symbols'],
                       cwd=ROOT/'apps/desktop',env=env,timeout=150,check=True)
        return
    kit=base/'tool'
    if args.package:
        shutil.copytree(args.package.resolve(strict=True),kit)
    else:
        kit.mkdir()
        shutil.copy2(ROOT/'scripts/Orange-Project.command',kit)
        shutil.copy2(ROOT/'target/debug/examples/orange-project',kit)
        for name,src in [('compile','project-compile'),('create','project-create'),('examples','project-checks')]:
            shutil.copytree(ROOT/'examples'/src,kit/name)
    model=args.runtime.resolve(strict=True)
    (base/'home').mkdir()
    env.update(OA_DESK_ROOT=str(base),OA_DESK_BRIDGE=str(args.bridge.resolve(strict=True)),
       ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()),
       ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_LLAMA_SERVER=str(model/'build/bin/llama-server'),
       ORANGE_CODER_GGUF=str(model/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    command=[tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub','--reporter','expanded','acceptance/project_desk_test.dart']
    if args.question_model_host:
        def handoff(root, _):
            assert root==base
            subprocess.run([*command,'--name','completed question becomes a local project draft'],
                           env=dict(env,OA_QUESTION_MODEL='1'),cwd=ROOT/'apps/desktop',timeout=180,check=True)
        runpy.run_path(str(ROOT/'scripts/check-chat.py'))['local'](
            base,SimpleNamespace(model_host=args.question_model_host,runtime=model,references=False,gateway=False),
            run_case=handoff)
    elif args.git:
        repo=kit/'examples/rust'
        assert not (repo/'.git').exists() and repo.resolve().is_relative_to(base.resolve())
        def git(*argv):
            return subprocess.check_output(['/usr/bin/git','-c','core.hooksPath=/dev/null',
                '-c','core.fsmonitor=false','-c','commit.gpgSign=false',*argv],cwd=repo)
        git('init','-q')
        git('add','Cargo.toml','Cargo.lock','src','tests')
        git('commit','-qm','isolated project desk fixture')
        env['OA_GIT_BASE']=git('rev-parse','HEAD').decode().strip()
        source=repo/'src/sum.rs'
        source.write_text('pub fn sum(a:i32,b:i32)->i32 { a + b }\\n')
        (repo/'src/local.rs').write_text('pub fn local() {}\\n')
        subprocess.run([*command,'--name','Git comparison from project session'],
            cwd=ROOT/'apps/desktop',env=env,timeout=135,check=True)
    elif args.schedule:
        assert args.package and (kit/'application/Cargo.toml').is_file()
        for phase in ('draft','generate','approve','finish','interrupt','revoke'):
            subprocess.run([*command,'--name','Durable project schedule across paired processes'],
                cwd=ROOT/'apps/desktop',env=dict(env,OA_SCHEDULE_PHASE=phase),timeout=430,check=True)
    elif args.restart or args.roles or args.revoke:
        roles=args.roles or args.revoke
        if roles:env['OA_REVIEW_SETUP']='1'
        for phase in (('plan','publish') if roles else ('plan','publish','verify')):
            subprocess.run([*command,'--name','Project goal across process boundaries'],
                cwd=ROOT/'apps/desktop',env=dict(env,OA_GOAL_PHASE=phase),timeout=430,check=True)
        if roles:
            for phase in (('start','revoke') if args.revoke else ('start','interrupt','finish')):
                subprocess.run([*command,'--name','Goal role checks with independent clients'],
                    cwd=ROOT/'apps/desktop',env=dict(env,OA_ROLE_PHASE=phase),timeout=430,check=True)
    else:
        if args.name:command+=['--name',args.name]
        subprocess.run(command,cwd=ROOT/'apps/desktop',env=env,timeout=730,check=True)
    assert not list(kit.rglob('orange-project.json'))
    assert not (base/'home/.rustup').exists()

if __name__=='__main__':
    if not __debug__:raise RuntimeError('Assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    parser.add_argument('--runtime',type=Path)
    parser.add_argument('--package',type=Path)
    tests=parser.add_mutually_exclusive_group()
    tests.add_argument("--symbols",action="store_true",help="Search the actual Rust and Dart source trees offline")
    tests.add_argument("--git",action="store_true")
    tests.add_argument('--question-model-host',type=Path,help='Use the pinned 0.5B test host with an isolated Studio project')
    tests.add_argument('--name')
    tests.add_argument('--restart',action='store_true')
    tests.add_argument('--schedule',action='store_true',help='Real packaged Rust app schedule across separate paired clients')
    tests.add_argument('--roles',action='store_true')
    tests.add_argument('--revoke',action='store_true')
    args=parser.parse_args()
    if not args.symbols and args.runtime is None:parser.error('--runtime required for project execution')
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='oa-desk-case-',dir='/private/tmp') as tmp:exercise(Path(tmp),args)
