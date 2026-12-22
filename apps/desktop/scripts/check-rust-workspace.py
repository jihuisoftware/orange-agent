#!/usr/bin/env python3.12
"""Three real Flutter clients against the pinned Linux test fixture, over private forwarded TLS."""
import argparse
import contextlib
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import selectors
import shutil
import subprocess
import tarfile
import tempfile
from urllib.parse import urlsplit
from environment import APP,ROOT,tool_environment



def cargo_example(args,root,env,tools):
    project=root/'domain'
    with tarfile.open(args.package) as kit:
        for file in kit:
            if file.isfile() and file.name.startswith('workspace/'):
                path=Path(file.name).relative_to('workspace')
                assert '..' not in path.parts
                (project/path).parent.mkdir(parents=True,exist_ok=True)
                (project/path).write_bytes(kit.extractfile(file).read())
        (root/'archives').mkdir()
        (root/'archives/itoa-1.0.18.crate').write_bytes(kit.extractfile('archives/itoa-1.0.18.crate').read())
    assert len([p for p in project.rglob('*') if p.is_file()])==8
    if args.case=='compile_error':
        with (project/'crates/labels/src/lib.rs').open('a') as f:f.write('\nfn bad()->u32{"bad"}\n')
    elif args.case=='incomplete':
        for test in project.glob('crates/*/tests/rules.rs'):
            test.write_text(test.read_text().replace('#[test]','#[test] #[ignore]',1))
    (project/'.env').write_text('hidden fixture')
    (project/'local.rs').write_text('not part of this project')
    if args.case!='passed':return None
    home=root/'coder'
    home.mkdir()
    runtime=args.runtime.resolve(strict=True)
    runner=args.runner.resolve(strict=True)
    local=dict(env,HOME=str(home),ORANGE_CARGO=str(tools['cargo'].resolve()),
               ORANGE_CRATE_DIR=str(root/'archives'),ORANGE_EXPORT_REPORT='1',
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
    def run_tool(action,*extra):
        result=subprocess.run([runner,action,project,*extra],cwd=root,env=local,text=True,capture_output=True,timeout=400,
                input='Normalize labels by trimming whitespace and converting to lowercase. A label needs review if and only if it is empty after trimming.\n')
        assert result.returncode==0,(action,result.stderr[-240:])
        return json.loads((project/'orange-project.json').read_bytes())
    def inventory():
        return {str(p.relative_to(project)):hashlib.sha256(p.read_bytes()).hexdigest() for p in project.rglob('*')
                if p.is_file() and p.name!='orange-project.json'}
    before=inventory()
    suggestion=run_tool('code')
    assert suggestion['phase']=='proposed' and suggestion['verified']['passed']==4 and inventory()==before
    applied=run_tool('apply',suggestion['receipt'])
    assert applied['phase']=='applied' and applied['verified']['passed']==4
    assert {k for k,v in inventory().items() if before[k]!=v}=={'crates/labels/src/lib.rs','crates/review/src/lib.rs'}
    def restore():
        reverted=run_tool('rollback',applied['receipt'])
        assert reverted['verified']['failed']==2 and inventory()==before
        print('CARGO_LOCAL fixed=2 tests=4 restored=true',flush=True)
    return restore

def run(args,root,config):
    env,tools=tool_environment()
    env['ORANGE_SYNC_GOAL']='1' if args.sync_goal else '0'
    env['ORANGE_ZH_REPLAN']='1' if args.zh_replan else '0'
    assert args.goal or args.case!="mismatch"
    assert re.fullmatch(r'[a-zA-Z0-9_][a-zA-Z0-9_.@-]+',args.host)
    assert re.fullmatch(r'/var/tmp/oa-project\.[A-Za-z0-9]+/kit',args.remote)
    assert args.socket.is_socket() and args.socket.stat().st_uid==os.getuid()
    assert hashlib.sha256(args.package.read_bytes()).hexdigest()==config['producer_archive_sha256']
    restore=None
    if args.goal:
        assert args.cargo and args.case in ('passed','mismatch','test_failed','revoked')
        if args.case=='revoked':assert args.utilities_source and args.restart_worker
        project=root/'domain'
        if args.utilities_source:
            from cargo_source_case import APP_TASK, TASK, REVISION, materialize
            app=args.runner.resolve().parent/'application' if args.application else None
            if app:
                assert app.is_dir() and not app.is_symlink() and all(not p.is_symlink() for p in app.rglob('*'))
                expected=ROOT/'examples/project-application'
                def tree(folder):
                    return {p.relative_to(folder):p.read_bytes() for p in folder.rglob('*') if p.is_file()}
                assert tree(expected)==tree(app)
            if args.zh_replan:
                replan=runpy.run_path(str(ROOT/'scripts/check-rust-replan.py'))
                replan['materialize'](project,args.utilities_source,app)
                env['ORANGE_UTILITIES_TASK']=replan['CHINESE']
            else:
                materialize(args.utilities_source, project,app)
                env['ORANGE_UTILITIES_TASK']=APP_TASK if app else TASK
            print('UTILITIES_SOURCE',REVISION,flush=True)
        else:
            env.pop('ORANGE_UTILITIES_TASK',None)
            shutil.copytree(ROOT/'examples/project-create/rust',project)
        if args.case!='passed':
            # Keep the total unchanged. A different test name or a Linux-only
            # failure must both prevent accepting the explicitly remote goal.
            linux_name='other_case' if args.case=='mismatch' else 'same_case'
            result={'mismatch':'true','test_failed':'false','revoked':'{std::thread::sleep(std::time::Duration::from_secs(30)); true}'}[args.case]
            tests=project/('utils/elapsed/tests' if args.utilities_source and not args.application else 'tests')
            (tests/'platform.rs').write_text(
              '#[cfg(not(target_os="linux"))] #[test] fn same_case(){assert!(true);}\n'
              f'#[cfg(target_os="linux")] #[test] fn {linux_name}(){{{{assert!({result});}}}}\n')
        (project/'.env').write_text('excluded file')
        def snapshot():return {p.relative_to(project):hashlib.sha256(p.read_bytes()).hexdigest() for p in project.rglob('*') if p.is_file()}
        before=snapshot()
        (root/'companion').mkdir()
        pin=config['cargo_vm_sha256']
        model=args.runtime.resolve(strict=True)
        env.update(ORANGE_RUN_ROOT=str(root),ORANGE_RUN_BRIDGE=str(args.bridge.resolve(strict=True)),
             ORANGE_RUST_PIN=pin,ORANGE_TEST_VERDICT=args.case,ORANGE_GOAL_RUNNER=str(args.runner.resolve(strict=True)),
             ORANGE_CARGO=str(tools['cargo'].resolve()),ORANGE_LLAMA_SERVER=str(model/'build/bin/llama-server'),
             ORANGE_CODER_GGUF=str(model/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
        env.pop('ORANGE_EXPORT_REPORT',None)
        env.pop('ORANGE_CRATE_DIR',None)
        env['ORANGE_APP_CASE']='1' if args.application else '0'
        subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub','--reporter','expanded',
                        'acceptance/goal_cargo_test.dart'],cwd=APP,env=dict(env,ORANGE_RUN_STAGE='prepare'),check=True,timeout=460)
        if args.zh_replan:
            kit=args.runner.resolve(strict=True).parent
            # The held-out probe installs three extra tests. It must never
            # mutate the already approved tree that is about to be uploaded.
            published=snapshot()
            independent_copy=root/'replan-copy'
            shutil.copytree(project,independent_copy)
            replan['check_held_out'](root,independent_copy,dict(env,ORANGE_CRATE_DIR=str(kit/'archives')),
                kit/'orange-project',{path.as_posix():h for path,h in before.items()},
                platform_case=args.case!='passed')
            assert snapshot()==published,'independent tests changed the approved snapshot'
            print('REPLAN_SNAPSHOT heldOutIsolated=true originalUnchanged=true',flush=True)
        elif args.utilities_source:
            after=snapshot()
            assert before.keys()==after.keys() and [str(p) for p in after if after[p]!=before[p]]==['src/main.rs' if args.application else 'utils/elapsed/src/lib.rs']
            from cargo_source_case import independent
            independent(project,root,env,runner=args.runner.resolve(strict=True),application=args.application)
        else:
            assert (project/'src/labels.rs').is_file()
    elif args.cargo:
        restore=cargo_example(args,root,env,tools)
        pin=config['cargo_vm_sha256']
    else:
        src=root/'domain/src'
        src.mkdir(parents=True)
        with tarfile.open(args.package) as kit:
            for name in ('lib.rs','identity.rs','price_units.rs'):
                (src/name).write_bytes(kit.extractfile('crates/domain/src/'+name).read())
        if args.case=='compile_error':
            with (src/'lib.rs').open('a') as f:f.write('\nfn invalid_result()->u16{"fail"}\n')
        if args.case=='test_failed':
            with (src/'lib.rs').open('a') as f:f.write('\n#[test] fn expected_failure(){assert_eq!(3,7);}\n')
        if args.case=='incomplete':
            (src/'lib.rs').write_text('mod identity; mod price_units;')
            for name in ('identity','price_units'):(src/(name+'.rs')).write_text('pub fn value()->u8{42}')
        (src/'local.rs').write_text('not part of this project')
        (src/'.env').write_text('private fixture')
        pin=config['rust_vm_sha256']
    ssh=['ssh','-S',str(args.socket),'-o','BatchMode=yes','-o','StrictHostKeyChecking=yes','-o','ConnectTimeout=8']
    # The reviewed Linux fixture creates an ephemeral state dir and loopback-only node.
    if args.restart_worker:
        assert args.goal and args.utilities_source and args.case in ('passed','revoked')
        digest=hashlib.sha256((ROOT/'scripts/check-cargo-restart.py').read_bytes()).hexdigest()
        agent=f'echo "{digest}  ../check-cargo-restart.py" | sha256sum --quiet -c - && exec python3 -I ../check-cargo-restart.py {pin} {args.case}'
    else:
        agent='exec python3 -I scripts/check-rust-vm-link.py --agent --pin '+pin+(' --cargo' if args.cargo else '')
    process=subprocess.Popen([*ssh,args.host,'cd '+args.remote+' && '+agent],
                             stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True)
    def reply(timeout):
        with selectors.DefaultSelector() as sel:
            sel.register(process.stdout,selectors.EVENT_READ)
            assert sel.select(timeout),'timeout waiting for Linux node'
        line=process.stdout.readline()
        assert line,'Linux node stopped'
        return line.strip()
    def send(value):
        process.stdin.write(value+'\n')
        process.stdin.flush()
    try:
        offer=json.loads(reply(45))
        addr=urlsplit(offer['endpoint'])
        assert addr.hostname=='127.0.0.1' and addr.scheme=='https'
        (root/'pair.json').write_text(json.dumps(offer))
        route=f'127.0.0.1:{addr.port}:127.0.0.1:{addr.port}'
        env.update(ORANGE_RUN_ROOT=str(root),ORANGE_RUN_BRIDGE=str(args.bridge.resolve(strict=True)),
                   ORANGE_RUN_DEVICE=offer['device'],ORANGE_RUN_ENDPOINT=offer['endpoint'],
                   ORANGE_RUST_PIN=pin,ORANGE_TEST_VERDICT=args.case,ORANGE_MULTI='1' if args.cargo else '0')
        @contextlib.contextmanager
        def link():
            def mode(op):
                subprocess.run([*ssh,'-O',op,'-L',route,args.host],check=True,timeout=15)
            mode('forward')
            try:yield
            finally:mode('cancel')
        def client(stage):
            with (contextlib.nullcontext() if stage=='offline' else link()):
                subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                                '--reporter','expanded','acceptance/goal_cargo_test.dart' if args.goal else 'acceptance/rust_workspace_test.dart'],
                               cwd=APP,env=dict(env,ORANGE_RUN_STAGE=stage),timeout=90,check=True)
        client('create')
        (root/'pair.json').unlink()
        client('execute')
        send('offline')
        answer=json.loads(reply(85))
        if args.restart_worker:
            assert answer['restarted'] and answer['same_order'] and answer['phase']==('running' if args.case=='revoked' else 'completed')
        if args.case=='revoked':
            assert answer['sha'] is None
        else:
            assert re.fullmatch('[0-9a-f]{64}',answer['sha'])
            env['ORANGE_EXPECTED_REPORT']=answer['sha']
        phases=4 if args.goal else 3
        if args.sync_goal and args.case!='revoked':
            client('offline')
            client('watch')
            phases+=2
        client('collect')
        send('verify')
        assert reply(45 if args.restart_worker else 15)=='purged'
        assert process.wait(30)==0
        if args.goal:
            assert before==snapshot()
            print(f'GOAL_CARGO restored=true independentProcesses={phases}',flush=True)
        if args.restart_worker:
            print('UTILITIES_RESTART queued=true sameOrder=true purgeSurvived=true',flush=True)
        if restore:restore()
        print('KVM_UI',json.dumps(dict(verdict=args.case,flutter_processes=phases,profile=pin,report=answer['sha'],
              disconnected_during_run=True,ssh_management=True,deleted=True,revoked=True)),flush=True)
    finally:
        process.stdin.close()
        if process.poll() is None:process.wait(40)


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--case',choices=['passed','mismatch','compile_error','test_failed','incomplete','revoked'],required=True)
    parser.add_argument('--restart-worker', action='store_true',help='Restart the disposable Linux node around the queued task and after purging')
    parser.add_argument('--cargo',action='store_true')
    parser.add_argument('--goal',action='store_true')
    parser.add_argument('--sync-goal',action='store_true',help='Wait for approved Linux results before project review')
    parser.add_argument('--zh-replan',action='store_true',help='Verify the three-file Chinese repair, then test the same snapshot on Linux')
    parser.add_argument('--application',action='store_true',help='Include the packaged binary, mixed crate and transitive dependencies')
    parser.add_argument('--utilities-source',type=Path,help='Local Codex Git checkout containing the pinned utilities')
    parser.add_argument('--runtime',type=Path)
    parser.add_argument('--runner',type=Path)
    parser.add_argument('--host',required=True)
    parser.add_argument('--remote',required=True)
    parser.add_argument('--socket',type=Path,required=True)
    parser.add_argument('--package',type=Path,required=True)
    parser.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-vm-ui-') as folder:
        args=parser.parse_args()
        if args.zh_replan and not args.sync_goal:parser.error('Chinese workspace requires --sync-goal')
        if args.sync_goal and not (args.goal and args.application):parser.error('Scheduled sync requires a paired application goal')
        if args.application and not args.utilities_source:parser.error('Application test requires pinned utilities')
        if (args.restart_worker or args.case=='revoked') and not (args.goal and args.cargo and args.utilities_source and args.restart_worker and args.case in ('passed','revoked')):
            parser.error('Restart checks require the pinned test workspace and passed or revoked mode')
        if args.utilities_source and not (args.goal and args.cargo):
            parser.error('Use the pinned workspace only with --goal --cargo')
        run(args,Path(folder),json.loads((ROOT/'config/owned-workspace.lock.json').read_bytes()))
