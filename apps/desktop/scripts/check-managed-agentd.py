"""Check an explicitly selected dev kit with an isolated, fixed 0.5B CPU profile."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import tempfile
import time


def check(kit, runtime, observe_idle):
    executable = kit / 'orange-agentd'
    manifest = json.loads((kit / 'Contents/Resources/OrangeModelService/manifest.json').read_bytes())
    sha = manifest['model']['sha256']
    if sha != '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db':
        raise ValueError('This check only accepts the approved Qwen2.5 0.5B model')
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='oa-life-') as name:
        profile = Path(name)
        folder = profile / 'models'
        folder.mkdir(mode=0o700)
        weight = folder / (sha + '.gguf')
        shutil.copyfile(runtime / weight.name, weight)
        with weight.open('rb') as src:
            assert hashlib.file_digest(src, 'sha256').hexdigest() == sha
        env = dict(PATH='/usr/bin:/bin', HOME=name, ORANGE_AGENTD_APP=str(kit))
        process = subprocess.Popen([executable, 'serve', profile, '--managed'],
                                   env=env, cwd=profile, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            if not select.select([process.stdout], [], [], 145)[0]:
                raise RuntimeError('service startup timeout')
            if not process.stdout.readline().startswith(b'orange-agentd ready v1'):
                process.wait(timeout=15)
                raise RuntimeError('service startup failed ' + process.stderr.read()[:96].decode(errors='replace'))
            instance = None

            def call(op, error=None, **args):
                message = dict(instance=instance, command=dict(op=op, **args))
                result = subprocess.run([executable, 'client', profile], cwd=profile, env=env,
                                        text=True, input=json.dumps(message), capture_output=True,
                                        timeout=160, check=True)
                reply = json.loads(result.stdout)
                assert reply['error'] == error, (op, reply['error'])
                return reply

            initial = call('status')
            instance = initial['instance']
            previous = initial['value']['local']['instance_id']
            assert previous and not initial['value']['jobs']
            target = 'local-' + sha

            def preview():
                return call('preview', target=target, text='Reply only with the word Orange.',
                            limit=128, codex=False)['value']['ticket']

            unused = preview()
            assert call('release_model', instance_id=previous)['value']['state'] == 'idle'
            assert call('models', include_owned=False)['value'] == []
            current = call('wake_model')['value']['instance_id']
            assert current and current != previous
            call('release_model', instance_id=previous, error='MODEL_CHANGED')
            call('confirm', ticket=unused, error='APPROVAL_INVALID')
            call('suspend')
            ticket = preview()
            job = call('confirm', ticket=ticket)['value']['job']
            call('release_model', instance_id=current, error='MODEL_BUSY')
            call('resume')
            end = time.monotonic() + 125
            while True:
                row, = call('status')['value']['jobs']
                assert row['id'] == job
                if row['phase'] not in ('queued', 'running'):
                    break
                assert time.monotonic() < end
                time.sleep(1)
            assert row['phase'] == 'done', row['issue']
            assert 'orange' in call('answer', job=job)['value']['answer'].lower()
            print('PASS manual release, explicit wake, stale instance, stale approval, queue guard and 0.5B answer', flush=True)
            if observe_idle:
                start = time.monotonic()
                while time.monotonic() - start < 345:
                    if call('status')['value']['local']['state'] == 'idle':
                        break
                    time.sleep(3)
                else:
                    raise RuntimeError('managed model not released')
                elapsed = time.monotonic() - start
                assert elapsed >= 295 and not (profile / 'engine-ipc/engine.sock').exists()
                assert call('models', include_owned=False)['value'] == []
                assert call('receipt', ticket=ticket)['value']['job'] == job
                print(f'PASS idle model unloaded after {elapsed:.1f}s, socket removed, original job preserved')
            call('shutdown')
            assert process.wait(timeout=30) == 0 and not (profile / 'agent.sock').exists()
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=45)


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('Assertions required')
    cli = argparse.ArgumentParser()
    cli.add_argument('--kit', type=Path, required=True)
    cli.add_argument('--runtime', type=Path, required=True)
    cli.add_argument('--observe-idle', action='store_true')
    args = cli.parse_args()
    os.umask(0o077)
    check(args.kit.resolve(strict=True), args.runtime.resolve(strict=True), args.observe_idle)
