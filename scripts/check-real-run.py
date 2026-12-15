#!/usr/bin/env python3
"""Opt-in, explicit artifacts: real CPU model through the desktop Rust Host API.

Never searches adjacent repositories, downloads models, opens user workspaces,
or grants product tools automatic approval. All consent targets are owned fixtures.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import selectors
import shutil
import socket
import subprocess
import tempfile
import time
import uuid
import sqlite3
from environment import ROOT, tool_environment


def digest(path):
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for data in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(data)
    return value.hexdigest()


def write(path, value):
    with path.open('w') as stream:
        json.dump(value, stream)
    path.chmod(0o600)


def restricted_run(base, *inputs):
    """Isolate unbundled test processes. The release app has its own sandbox."""
    project = ROOT.parents[3] if ROOT.parent.name == 'worktrees' and ROOT.parent.parent.name == '.local' else ROOT
    paths = [project, Path('/Applications/Xcode.app'), Path('/Library/Developer'),
             Path('/opt/homebrew'), Path.home()/'.rustup', Path.home()/'.cargo']
    env = {'HOME':str(base), 'PATH':'/usr/bin:/bin', 'TMPDIR':str(base), 'LANG':'en_US.UTF-8'}
    policy = ('(version 1)(allow default)(deny network-outbound (remote ip "*:*"))'
              '(deny network-inbound (local ip "*:*"))(deny file-read* ' +
              ' '.join('(subpath '+json.dumps(str(p))+')' for p in paths)+')')
    prefix = ['/usr/bin/sandbox-exec', '-p', policy]
    def probe(*args):
        return subprocess.run([*prefix,*args],cwd=base,env=env,text=True,capture_output=True,timeout=8)
    if probe('/bin/echo','control').stdout.strip()!='control':
        raise RuntimeError('Offline positive control failed')
    canary = project/'README.md'
    blocked = probe('/bin/cat',canary)
    if not canary.is_file() or not blocked.returncode or 'Operation not permitted' not in blocked.stderr:
        raise RuntimeError('Workspace access was not denied')
    with socket.socket() as listener:
        listener.bind(('127.0.0.1',0))
        listener.listen()
        blocked = probe('/usr/bin/nc','-v','-z','127.0.0.1',str(listener.getsockname()[1]))
        if not blocked.returncode or 'Operation not permitted' not in blocked.stderr:
            raise RuntimeError('IP egress negative control failed')
    outputs = []
    for src in inputs:
        dest = base / src.name
        shutil.copy2(src,dest)
        if digest(dest)!=digest(src):
            raise RuntimeError('Staging changed a local executable or model')
        outputs.append(dest)
    return prefix,env,outputs


def main():
    parser = argparse.ArgumentParser()
    for option in ['model-lock', 'build-manifest', 'model', 'backend', 'model-host']:
        parser.add_argument('--' + option, type=Path, required=True)
    parser.add_argument('--memory', action='store_true', help='Exercise a task-scoped approved memory read')
    parser.add_argument('--memory-write', action='store_true', help='Exercise a model-proposed write with exact test-owner approval')
    parser.add_argument('--qualification-7b', action='store_true', help='Use the existing hash-pinned merged Qwen2.5-7B fixture for a separate CPU qualification')
    parser.add_argument('--offline-isolated', action='store_true',
                        help='Deny IP and checkout reads for the small-model CLI probes on macOS')
    parser.add_argument('--txt',action='store_true',help='Two separately authorized offline TXT questions')
    parser.add_argument('--workflows',action='store_true',help='Private code review and document outline with real 0.5B')
    args = parser.parse_args()
    if args.workflows and (args.txt or args.memory or args.memory_write or not args.offline_isolated):
        parser.error('Use --workflows only with --offline-isolated')
    if args.txt and (args.memory or args.memory_write or not args.offline_isolated):
        parser.error('Use --txt only with --offline-isolated')
    if args.offline_isolated and (args.qualification_7b or os.uname().sysname!='Darwin'):
        parser.error('The offline probe requires macOS and the small-model profile')
    if args.memory and args.memory_write:parser.error('Select one memory scenario')
    os.umask(0o077)
    report_dir = ROOT / ('.local/real-memory-write' if args.memory_write else '.local/real-memory-run' if args.memory else '.local/real-run')
    if args.workflows:
        report_dir = ROOT / ".local/real-workflows"
    if args.txt:
        report_dir = ROOT / ".local/real-txt"
    if args.qualification_7b:
        if not (args.memory or args.memory_write):
            parser.error('7B qualification is available for the memory scenarios')
        report_dir = report_dir.with_name(report_dir.name + '-7b')
    if args.offline_isolated:
        report_dir = report_dir.with_name(report_dir.name + '-offline')
    report_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    report = {'passed': False, 'phase': 'preparing', 'test_run_id': uuid.uuid4().hex}
    write(report_dir / 'last-report.json', report)
    lock = json.loads(args.model_lock.read_text())
    build = json.loads(args.build_manifest.read_text())
    model, backend, executable = [p.resolve(strict=True) for p in [args.model, args.backend, args.model_host]]
    if args.qualification_7b:
        lock['model'] = {'sha256': '1875fb29e8c91c86615c00e92d8b4114e56bc24359adb5a8db8b36452fae4a49', 'bytes': 4683073536}
        report['model_profile'] = 'Qwen2.5-7B-Instruct-Q4_K_M, local merged qualification artifact'
    if model.stat().st_size != lock['model']['bytes'] or digest(model) != lock['model']['sha256']:
        raise RuntimeError('Pinned real model size/digest differs')
    if build['backend_commit'] != lock['backend']['commit'] or build['gpu_enabled'] or digest(backend) != build['executable_sha256']:
        raise RuntimeError('Verified fixed CPU backend required')
    environment, tools = tool_environment()
    subprocess.run([str(tools['cargo']), 'build', '-p', 'orange-desktop-bridge', '--example', 'run-acceptance', '--locked', '--offline'], cwd=ROOT, env=environment, check=True)
    report.update({'model_sha256': lock['model']['sha256'], 'backend_commit': lock['backend']['commit'],
                   'model_host_sha256': digest(executable), 'runtime_commit': json.loads((ROOT / 'config/runtime.lock.json').read_text())['origin_commit']})
    with tempfile.TemporaryDirectory(prefix='oa-desktop-', dir='/private/tmp' if os.uname().sysname == 'Darwin' else None) as temporary:
        base = Path(temporary).resolve()
        private, workspace = base / 'h', base / 'w'
        runtime = private / ('durable-model-state-' * 6)
        ipc = base / 'm'
        runtime.mkdir(parents=True, mode=0o700)
        private.chmod(0o700)
        workspace.mkdir(mode=0o700)
        ipc.mkdir(mode=0o700)
        prefix = []
        runner = ROOT/'target/debug/examples/run-acceptance'
        if args.offline_isolated:
            prefix,environment,paths = restricted_run(base,model,backend,executable,runner)
            model,backend,executable,runner = paths
            report.update(denied_ip_control=True, denied_checkout_control=True,
                          test_executables_only=True, clean_mac=False)
        import_config=base/'import.json'
        descriptor=lock['model']
        if args.qualification_7b:
            installed = model
            report['model_source'] = 'existing verified qualification file'
        else:
            write(import_config,{'source':str(model),'cache':str(private/'models'),'url':'https://huggingface.co/'+descriptor['repository']+'/resolve/'+descriptor['revision']+'/'+descriptor['file'],'sha256':descriptor['sha256'],'bytes':descriptor['bytes']})
            import_command=[*prefix,str(runner),'--import',str(import_config)]
            imported=json.loads(subprocess.check_output(import_command,cwd=base,env=environment,text=True,timeout=180))
            reused=json.loads(subprocess.check_output(import_command,cwd=base,env=environment,text=True,timeout=180))
            if imported!={'imported':True,'cached':False,'sha256':descriptor['sha256'],'bytes':str(descriptor['bytes'])} or reused!={**imported,'cached':True}:
                raise RuntimeError('Actual private model import/cache reuse failed')
            installed=private/'models'/(descriptor['sha256']+'.gguf')
            if digest(installed)!=descriptor['sha256'] or installed.stat().st_nlink!=1 or (installed.stat().st_dev,installed.stat().st_ino)==(model.stat().st_dev,model.stat().st_ino):
                raise RuntimeError('Installed artifact is not an independently verified copy')
            report['actual_private_model_import']=True
            report['verified_cache_reuse']=True
        report['separate_private_ipc'] = True
        report['durable_socket_path_bytes'] = len(os.fsencode(runtime / 'engine.sock'))
        report['actual_socket_path_bytes'] = len(os.fsencode(ipc / 'engine.sock'))
        if report['durable_socket_path_bytes'] <= 100 or report['actual_socket_path_bytes'] > 100:
            raise RuntimeError('Long-state/short-IPC regression not exercised')
        sentinel = 'ORANGE_DESKTOP_' + uuid.uuid4().hex
        if not (args.memory or args.memory_write):
            (workspace / 'proof.txt').write_text(sentinel + '\n')
        nonce, instance = uuid.uuid4().hex + uuid.uuid4().hex, uuid.uuid4().hex
        context_tokens = 8192 if args.qualification_7b else 4096
        report['profile_context_tokens'] = context_tokens
        write(runtime / 'profile.json', {'protocol': 1, 'runtime_directory': str(runtime), 'socket_directory': str(ipc), 'executable': str(backend),
              'executable_sha256': build['executable_sha256'], 'model': str(installed), 'model_sha256': lock['model']['sha256'],
              'model_bytes': lock['model']['bytes'], 'model_version': 'qwen-desktop-acceptance-v1', 'context_tokens': context_tokens,
              'startup_timeout_seconds': 120, 'control_nonce': nonce, 'instance_id': instance})
        config = base / 'acceptance.json'
        write(config, {'private_root': str(private), 'service_root': str(runtime), 'workspace': str(workspace), 'sentinel': sentinel, 'memory': args.memory,'memory_write':args.memory_write,
                       'workflows':args.workflows, 'txt':args.txt, 'decline_first': args.offline_isolated and not (args.workflows or args.txt or args.memory or args.memory_write)})
        with (runtime / 'host.log').open('w') as log:
            host = subprocess.Popen([*prefix,str(executable), str(runtime / 'profile.json')], cwd=base, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=log, text=True, env={'PATH': '/usr/bin:/bin'})
            child = None
            try:
                host.stdin.write('auth ' + nonce + '\n')
                host.stdin.flush()
                with selectors.DefaultSelector() as selector:
                    selector.register(host.stdout, selectors.EVENT_READ)
                    deadline = time.monotonic() + 125
                    while time.monotonic() < deadline:
                        if host.poll() is not None:
                            raise RuntimeError('Model host exited before ready')
                        host.stdin.write('ping\n'); host.stdin.flush()
                        if selector.select(5):
                            ready = json.loads(host.stdout.readline())
                            break
                    else:
                        raise RuntimeError('Model readiness deadline')
                if ready['record']['phase'] != 'ready' or ready['record']['instance_id'] != instance:
                    raise RuntimeError('Wrong model instance')
                child = subprocess.Popen([*prefix,str(runner), str(config)], cwd=base, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=environment)
                for _ in range(60):
                    try:
                        output, error = child.communicate(timeout=5)
                        break
                    except subprocess.TimeoutExpired:
                        host.stdin.write('ping\n'); host.stdin.flush()
                else:
                    raise RuntimeError('Desktop Run acceptance deadline')
                if child.returncode:
                    raise RuntimeError('Desktop API acceptance failed: ' + error[:1800])
                result = json.loads(output)
                if args.offline_isolated and not (args.workflows or args.txt or args.memory or args.memory_write):
                    denied = result.pop('declined_run')
                    if not denied:
                        raise RuntimeError('Missing independent declined run')
                    with sqlite3.connect((private / 'host.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                        counts = db.execute("""SELECT
                            (SELECT count(*) FROM approvals WHERE operation_id IN
                             (SELECT operation_id FROM operations WHERE run_id=?1)),
                            (SELECT count(*) FROM events WHERE run_id=?1 AND kind='operation.dispatching'),
                            (SELECT count(*) FROM operations WHERE run_id=?1 AND
                             (result_json IS NOT NULL OR model_result IS NOT NULL)),
                            (SELECT count(*) FROM events WHERE run_id=?1 AND kind='run.cancelled')""",
                            (denied,)).fetchone()
                    if counts != (0,0,0,1):
                        raise RuntimeError('Unexpected cancelled read evidence: '+str(counts))
                    result.update(declined_before_read=True,declined_dispatch_count=counts[1],
                                  declined_result_count=counts[2],still_cancelled_on_reopen=True)
                report.update(result)
                report['phase'] = 'validated'
            except Exception as error:
                report['phase'] = 'failed'
                report['failure'] = str(error)[:2000]
                database = private / 'host.sqlite'
                if database.is_file():
                    with sqlite3.connect(database.as_uri() + '?mode=ro', uri=True) as db:
                        report['events'] = [row[0] for row in db.execute('SELECT kind FROM events ORDER BY rowid DESC LIMIT 20')]
                        report['tool_states'] = db.execute('SELECT tool_version,state FROM operations LIMIT 20').fetchall()
                        if args.memory:
                            report['read_arguments'] = db.execute('''SELECT json_extract(request_json,'$.arguments.mode'),json_extract(request_json,'$.arguments.start_byte'),json_extract(request_json,'$.arguments.max_bytes'),json_extract(request_json,'$.arguments.expected_version'),error_code FROM operations WHERE tool_version='memory_read.v2' LIMIT 20''').fetchall()
                raise
            finally:
                if child is not None and child.poll() is None:
                    child.kill(); child.wait()
                host.stdin.close()
                host.wait(timeout=15)
                record = runtime / 'process.json'
                report['model_stopped'] = record.is_file() and json.loads(record.read_text())['phase'] == 'stopped'
                report['passed'] = report['passed'] and report['model_stopped']
                if report['passed']:
                    report['phase'] = 'complete'
                write(report_dir / 'last-report.json', report)
                if not report['model_stopped']:
                    raise RuntimeError('Model cleanup unconfirmed; no resource release claim')
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
