#!/usr/bin/env python3.12
"""Run the disposable local or single-owner TLS chat test. No automatic downloads."""
import argparse
import hashlib
import http.client
import socket
import time
import json
import os
from pathlib import Path
import selectors
import shutil
import subprocess
import tempfile
import threading
import uuid
import sys

from environment import ROOT, APP, tool_environment

MODEL = '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def interrupt_fixture(root):
    # Only mutate the throwaway profile created by this script, with the app closed.
    if root.parent!=Path('/private/tmp') or not root.name.startswith('oa-chat-test-') or (root/'client').resolve()!=root/'client':
        raise RuntimeError('Expected a disposable test directory')
    result=subprocess.run([sys.executable,'-I','-c',"""
import sqlite3,os
db=sqlite3.connect("personal-jobs.sqlite")
db.execute("ATTACH 'conversation-backups.sqlite' AS vault")
db.execute("PRAGMA main.cache_size=1")
db.execute("PRAGMA vault.cache_size=1")
db.execute("BEGIN IMMEDIATE")
assert db.execute("UPDATE studio_sessions_v1 SET title='should roll back' WHERE project='personal'").rowcount==1
assert db.execute("UPDATE vault.sealed_v1 SET body=zeroblob(131072)").rowcount==1
db.execute("CREATE TABLE unfinished(dummy BLOB)")
db.execute("INSERT INTO unfinished VALUES(zeroblob(131072))")
os._exit(71)
"""],cwd=root/'client',timeout=10)
    if result.returncode!=71:
        raise RuntimeError('Interrupted transaction was not exercised')
    for name in ('personal-jobs.sqlite','conversation-backups.sqlite'):
        if (root/'client'/(name+'-journal')).stat().st_size < 512:
            raise RuntimeError('Expected non-empty rollback journals')
    print('RESOURCE_CRASH interruptedWriter=true rollbackJournals=2')


def exercise(root, args, loopback=None):
    env, tools = tool_environment()
    env.update(ORANGE_CHAT_FIXTURE=str(root), ORANGE_CHAT_BRIDGE=str(args.bridge.resolve(strict=True)),
               ORANGE_CHAT_LAN='yes' if args.pair else 'no',
               ORANGE_CHAT_DEVICE=args.device or '', ORANGE_CHAT_ENDPOINT=args.endpoint or '')
    stages = ['project'] if args.project_runner else ['chat']
    if args.codex:
        stages = ['codex']
        if args.codex_batch:
            stages = ['batch-start','batch-resume']
            env.update(ORANGE_BATCH_RUNNER=str(args.codex_batch.resolve(strict=True)),
                       ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()))
        env['ORANGE_CODEX_RECHECK']='yes' if args.codex_recheck else 'no'
    if args.coding:
        stages = ['coding']
    if args.workspace_checks:
        stages = ['checks']
    if args.memory:
        stages = ['memory-create', 'memory-recall', 'memory-removed']
    if args.gateway:
        stages = ['loopback' if loopback else 'gateway']
        if loopback:
            env['ORANGE_TEST_LISTENER'] = str(loopback)
    if args.references:
        stages = ['references-use','references-reopen','references-offline']
    if args.studio:
        stages = ['studio-create', 'studio-resume', 'studio-ui']
    if args.resources:
        stages=['resource-create','resource-reopen','resource-verify']
        if args.previous_build18:
            from resource_upgrade import previous
            previous(root,env,tools['flutter'],args.previous_build18,'seed')
            stages.append('resource-return')
    if args.extensions:
        stages=['extension-create','extension-reopen']
    if args.missions:
        stages = ['mission-create','mission-run','mission-review']
    if args.goal_restart:
        stages = ['create', 'resume', 'verify']
    for stage in stages:
        if stage=='resource-return':
            previous(root,env,tools['flutter'],args.previous_build18,'rollback')
        if stage=='resource-reopen':
            interrupt_fixture(root)
        env['ORANGE_GOAL_STAGE'] = stage
        subprocess.run([tools['flutter'], '--suppress-analytics', '--no-version-check', 'test',
                        '--no-pub', '--reporter', 'expanded', 'acceptance/chat_gateway_test.dart'],
                       env=env, cwd=APP, timeout=360, check=True)
        if stage in ("batch-start", "batch-resume"):
            from codex_recheck import verify_progress
            verify_progress(root, stage)


def local(root, args, *, run_case=exercise):
    weights = args.runtime.resolve(strict=True)
    executable = args.model_host.resolve(strict=True)
    build = json.loads((weights/'build.json').read_text())
    backend = weights/'build/bin/llama-server'
    model = weights/(MODEL + '.gguf')
    if (build['gpu_enabled'] is not False or digest(backend) != build['executable_sha256']
            or digest(model) != MODEL or build['model_sha256'] != MODEL):
        raise ValueError('Expected the verified local 0.5B CPU fixture')
    service = root/'client/service'
    service.mkdir(parents=True)
    nonce = uuid.uuid4().hex + uuid.uuid4().hex
    profile = service/'profile.json'
    profile.write_text(json.dumps(dict(protocol=1, runtime_directory=str(service),
        executable=str(backend), executable_sha256=build['executable_sha256'],
        model=str(model), model_bytes=model.stat().st_size, model_sha256=MODEL,
        model_version='qwen-desktop-acceptance-v1', context_tokens=4096, startup_timeout_seconds=120,
        control_nonce=nonce, instance_id=uuid.uuid4().hex)))
    with subprocess.Popen([executable, profile], cwd=root, env={'PATH': '/usr/bin:/bin'},
                          text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
        done = threading.Event()

        def ping():
            ticks=0
            while not done.wait(.05) and child.poll() is None:
                if args.references and (root/'stop-fixture').is_file():
                    child.stdin.write('shutdown\n')
                    child.stdin.flush()
                    return
                ticks+=1
                if ticks==20:
                    child.stdin.write('ping\n')
                    child.stdin.flush()
                    ticks=0

        child.stdin.write('auth ' + nonce + '\n')
        child.stdin.flush()
        heartbeat = threading.Thread(target=ping, daemon=True)
        heartbeat.start()
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(child.stdout, selectors.EVENT_READ)
                if not selector.select(125):
                    raise RuntimeError('Model did not signal readiness')
                line=child.stdout.readline()
                if not line or json.loads(line)['record']['phase']!='ready':
                    raise RuntimeError('Local test host failed to start. Use the test-profile orange-model-host binary.')
            run_case(root, args)
        finally:
            done.set()
            heartbeat.join(3)
            child.stdin.close()
            child.wait(20)
            if not (service/'process.json').exists() and sys.exc_info()[0] is None:
                raise RuntimeError('No model lifecycle receipt')
            if (service/'process.json').exists() and json.loads((service/'process.json').read_bytes())['phase'] != 'stopped':
                raise RuntimeError('Model cleanup unconfirmed')


    if args.references:
        if not (root/'stop-fixture').exists():raise RuntimeError('missing shutdown exercise')
        markers=json.loads((root/'sentinels.json').read_bytes())
        databases=0
        for f in (root/'client').rglob('*'):
            if not f.is_file() or f.is_symlink():continue
            if f.suffix in ('.sqlite','.db'):databases+=1
            if f.stat().st_size>16*1024*1024:raise RuntimeError('unexpected fixture file size')
            data=f.read_bytes()
            if any(secret.encode() in data for secret in markers):raise RuntimeError('temporary reference persisted')
        if not databases:raise RuntimeError('no persistent store inspected')
        print('REFERENCES_STORAGE databases='+str(databases)+' leaked=0 serviceStopped=true',flush=True)
    if args.gateway:
        # Run sequentially so the two transports never load separate copies together.
        exercise_loopback(root, args, backend, model)


def exercise_loopback(root, args, backend, model):
    with socket.socket() as probe:
        probe.bind(('127.0.0.1', 0))
        port = probe.getsockname()[1]
    command = [backend, '--model', model, '--alias', 'orange-test-05b',
               '--host', '127.0.0.1', '--port', str(port), '--ctx-size', '4096',
               '--threads', '2', '--threads-http', '2', '--parallel', '1', '--n-gpu-layers', '0',
               '--no-ui', '--no-ui-mcp-proxy', '--jinja', '--no-context-shift']
    with subprocess.Popen(command, cwd=root, env={'PATH':'/usr/bin:/bin'}, stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as child:
        try:
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline and child.poll() is None:
                connection = http.client.HTTPConnection('127.0.0.1', port, timeout=2)
                try:
                    connection.request('GET', '/health')
                    if connection.getresponse().status == 200 and child.poll() is None:
                        break
                except OSError:
                    pass
                finally:
                    connection.close()
                time.sleep(.2)
            else:
                raise RuntimeError('Temporary model listener did not start')
            exercise(root, args, port)
            if child.poll() is not None:
                raise RuntimeError('Model listener exited early')
        finally:
            child.terminate()
            try:
                child.wait(15)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
                raise


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument('--bridge', type=Path, default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--runtime', type=Path)
    mode.add_argument('--pair', type=Path, help='Private single-use offer for an authorized test device only')
    parser.add_argument('--model-host', type=Path)
    parser.add_argument('--project-runner', type=Path, help='Prepare real Rust and Dart project reports before starting the local fixture')
    parser.add_argument('--coding',action='store_true',help='Use the pinned 0.5B coder to generate reports for desktop inspection')
    parser.add_argument('--workspace-checks',action='store_true',help='Exercise a disposable JS and SQL repair workspace')
    parser.add_argument('--memory', action='store_true', help='Check personal memory recall across process restarts')
    parser.add_argument('--gateway', action='store_true', help='Verify explicit routes on the isolated 0.5B service')
    parser.add_argument('--references',action='store_true',help='Temporary project file questions, cancellation and model interruption')
    parser.add_argument('--studio', action='store_true', help='Exercise saved projects across three independent desktop processes')
    parser.add_argument('--previous-build18',type=Path,help='Optional pinned V1.6 macOS app for cross-version data rehearsal')
    parser.add_argument('--resources',action='store_true',help='Validate local storage, interrupted transactions, encrypted session restore and revocation')
    parser.add_argument('--extensions', action='store_true', help='Verify private MCP discovery, grants, local skills and PNG/WAV tools')
    parser.add_argument('--sdk-python', type=Path, help='Optional interpreter with the pinned MCP Python SDK 1.26.0')
    parser.add_argument('--missions', action='store_true', help='Exercise approved agent graphs through three desktop processes')
    parser.add_argument('--goal-restart', action='store_true', help='Use three separate desktop processes to test recovery')
    parser.add_argument('--codex-batch', type=Path, help='With --codex, check two-file recovery with the local Orange-Project runner')
    parser.add_argument('--codex-recheck', type=Path, help='With --codex, validate an exact synthetic addition fix with this local Orange-Project binary')
    parser.add_argument('--codex', action='store_true', help='Isolated one-turn Codex app-server and the local 0.5B CPU fixture')
    parser.add_argument('--device')
    parser.add_argument('--endpoint')
    args = parser.parse_args()
    if args.codex_batch and (not args.codex or args.codex_recheck):
        parser.error('--codex-batch requires --codex without --codex-recheck')
    if args.codex_recheck and not args.codex:
        parser.error('--codex-recheck requires --codex')
    if args.codex:
        if not args.runtime or not os.environ.get("ORANGE_CODEX_BIN") or any(
            v for k,v in vars(args).items() if k not in {"runtime","bridge","model_host","codex","codex_recheck","codex_batch"}
        ):
            parser.error("--codex requires ORANGE_CODEX_BIN and a standalone --runtime fixture")
    if args.references and (args.pair or args.studio or args.project_runner or args.extensions or args.resources or args.missions or args.memory or args.gateway or args.goal_restart or args.workspace_checks):
        parser.error('reference tests require a dedicated local fixture')
    if args.previous_build18 and not args.resources:
        parser.error("Previous build requires --resources")
    if args.resources and (args.extensions or args.missions or args.pair or args.memory or args.project_runner or args.workspace_checks or args.gateway or args.goal_restart or args.studio):
        parser.error('Storage checks require a dedicated local model fixture')
    if args.sdk_python and not args.extensions:
        parser.error('SDK check requires --extensions')
    if args.extensions and (args.missions or args.pair or args.memory or args.project_runner or args.workspace_checks or args.gateway or args.goal_restart or args.studio):
        parser.error('Extension checks need a dedicated fixture')
    if args.missions and (args.pair or args.memory or args.project_runner or args.workspace_checks or args.gateway or args.goal_restart or args.studio):
        parser.error('Mission checks require a dedicated local model fixture')
    if args.coding and not args.project_runner:
        parser.error('Coding requires --project-runner')
    if args.memory and (args.gateway or args.studio or args.goal_restart or args.pair or args.project_runner or args.workspace_checks):
        parser.error('Memory checks require a dedicated local model fixture')
    if args.gateway and (args.studio or args.goal_restart or args.pair or args.project_runner or args.workspace_checks):
        parser.error('Gateway checks require a dedicated local model fixture')
    if args.studio and (args.goal_restart or args.pair or args.project_runner or args.workspace_checks):
        parser.error('Studio checks require a local model fixture')
    if args.project_runner and (args.pair or args.goal_restart or args.workspace_checks):
        parser.error('Project verification requires its own local fixture')
    if args.workspace_checks and (args.goal_restart or args.pair):
        parser.error('Use a local model for workspace checks')
    if args.goal_restart and args.pair:
        parser.error('Saved goals are local only')
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='oa-chat-test-') as folder:
        root = Path(folder)
        if args.project_runner:
            env, tools = tool_environment()
            (root/'home').mkdir()
            env.update(HOME=str(root/'home'),ORANGE_EXPORT_REPORT='1',
                       ORANGE_CARGO=str(tools['cargo'].resolve()),
                       ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()))
            source='project-coding' if args.coding else 'project-checks'
            if args.coding:
                runtime=args.runtime.resolve(strict=True)
                env.update(ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
                    ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
            for name in ('rust','dart'):
                folder=root/name
                shutil.copytree(ROOT/'examples'/source/name,folder)
                goal=('Normalize labels by trimming whitespace and converting to lowercase. '
                      'A label needs review if and only if it is empty after trimming.')
                subprocess.run([args.project_runner.resolve(strict=True),'code' if args.coding else 'plan',folder],
                               input=goal if args.coding else None,text=True,
                               cwd=root,env=env,check=True,timeout=405)
        if args.pair:
            if not args.device or not args.endpoint or args.pair.is_symlink() or args.pair.stat().st_mode & 0o077:
                parser.error('Provide a private pairing file and independently verified device and endpoint')
            (root/'pair.json').write_bytes(args.pair.read_bytes())
            exercise(root, args)
        else:
            if not args.model_host:
                parser.error('--runtime requires --model-host')
            if args.codex_batch:
                from codex_recheck import batch
                batch(root,lambda:local(root,args))
            elif args.codex_recheck:
                from codex_recheck import exercise as recheck
                recheck(root,args.codex_recheck,lambda:local(root,args))
            elif args.extensions:
                from extensions_fixture import fixtures
                with fixtures(root,args.sdk_python):
                    local(root,args)
            else:
                local(root, args)


if __name__ == '__main__':
    main()
