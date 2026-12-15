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

from environment import ROOT, APP, tool_environment

MODEL = '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db'


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def exercise(root, args, loopback=None):
    env, tools = tool_environment()
    env.update(ORANGE_CHAT_FIXTURE=str(root), ORANGE_CHAT_BRIDGE=str(args.bridge.resolve(strict=True)),
               ORANGE_CHAT_LAN='yes' if args.pair else 'no',
               ORANGE_CHAT_DEVICE=args.device or '', ORANGE_CHAT_ENDPOINT=args.endpoint or '')
    stages = ['project'] if args.project_runner else ['chat']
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
    if args.studio:
        stages = ['studio-create', 'studio-resume', 'studio-ui']
    if args.extensions:
        stages=['extension-create','extension-reopen']
    if args.missions:
        stages = ['mission-create','mission-run','mission-review']
    if args.goal_restart:
        stages = ['create', 'resume', 'verify']
    for stage in stages:
        env['ORANGE_GOAL_STAGE'] = stage
        subprocess.run([tools['flutter'], '--suppress-analytics', '--no-version-check', 'test',
                        '--no-pub', '--reporter', 'expanded', 'acceptance/chat_gateway_test.dart'],
                       env=env, cwd=APP, timeout=360, check=True)


def local(root, args):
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
            while not done.wait(1) and child.poll() is None:
                child.stdin.write('ping\n')
                child.stdin.flush()

        child.stdin.write('auth ' + nonce + '\n')
        child.stdin.flush()
        heartbeat = threading.Thread(target=ping, daemon=True)
        heartbeat.start()
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(child.stdout, selectors.EVENT_READ)
                if not selector.select(125) or json.loads(child.stdout.readline())['record']['phase'] != 'ready':
                    raise RuntimeError('Model failed to start')
            exercise(root, args)
        finally:
            done.set()
            heartbeat.join(3)
            child.stdin.close()
            child.wait(20)
            if json.loads((service/'process.json').read_bytes())['phase'] != 'stopped':
                raise RuntimeError('Model cleanup unconfirmed')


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
    parser.add_argument('--studio', action='store_true', help='Exercise saved projects across three independent desktop processes')
    parser.add_argument('--extensions', action='store_true', help='Verify private MCP discovery, grants, local skills and PNG/WAV tools')
    parser.add_argument('--sdk-python', type=Path, help='Optional interpreter with the pinned MCP Python SDK 1.26.0')
    parser.add_argument('--missions', action='store_true', help='Exercise approved agent graphs through three desktop processes')
    parser.add_argument('--goal-restart', action='store_true', help='Use three separate desktop processes to test recovery')
    parser.add_argument('--device')
    parser.add_argument('--endpoint')
    args = parser.parse_args()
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
            if args.extensions:
                from extensions_fixture import fixtures
                with fixtures(root,args.sdk_python):
                    local(root,args)
            else:
                local(root, args)


if __name__ == '__main__':
    main()
