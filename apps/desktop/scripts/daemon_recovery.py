"""One temporary personal queue with failed response reads and no repeat dispatch."""
from contextlib import contextmanager
import json
import os
import select
import sqlite3
import subprocess
import time


def send(binary, profile, instance, op, *, expected=None, **payload):
    body = json.dumps(dict(instance=instance, command=dict(op=op, **payload)))
    result = subprocess.run([binary, 'client', profile], input=body, capture_output=True,
                            env={'PATH': os.defpath, 'HOME': str(profile)}, text=True,
                            cwd=profile, check=True, timeout=45)
    frame = json.loads(result.stdout)
    assert frame['version'] == 1 and frame['error'] == expected, (op, frame['error'])
    if expected is None and instance is not None:
        assert frame['instance'] == instance
    return frame


@contextmanager
def local_service(binary, profile, *, missions=False):
    process = subprocess.Popen([binary, 'serve', profile, '--owned']+(['--missions'] if missions else []), cwd=profile,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               env={'PATH': os.defpath, 'HOME': str(profile)})
    try:
        assert select.select([process.stdout], [], [], 25)[0]
        assert process.stdout.readline().startswith(b'orange-agentd ready v1')
        state = send(binary, profile, None, 'status')
        flags = state['value']
        assert flags['local']['state'] == 'absent' and flags['owned'] and not flags['delegation']
        instance = state['instance']

        def call(op, **params):
            return send(binary, profile, instance, op, **params)['value']

        yield instance, call
        call('shutdown')
        assert process.wait(timeout=25) == 0
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=25)


def wait_post(profile, job):
    # A disconnected query must follow a real device acknowledgement. Never
    # interrupt admission or mutate the journal to simulate a lost receipt.
    deadline = time.monotonic() + 60
    path = profile / 'personal-jobs.sqlite'
    conn = sqlite3.connect(path.as_uri() + '?mode=ro', uri=True, timeout=3)
    try:
        while time.monotonic() < deadline:
            row = conn.execute('SELECT t.phase FROM studio_jobs_v1 j JOIN owned_tasks t '
                               'ON t.id=j.request WHERE j.id=?', [job]).fetchone()
            if row and row[0] in ('running', 'waiting_gpu', 'completed'):
                return row[0]
            time.sleep(0.05)
    finally:
        conn.close()
    raise TimeoutError('No confirmed task. Do not resubmit.')


def check(binary, tmp, model, client, tunnel):
    profile = tmp / 'client'
    prompt = 'Repeat this exact verification token without commentary: ORANGE_RECOVERY_924'
    with tunnel():
        client('pair')
        with local_service(binary, profile) as (first, call):
            call('suspend')
            assert call('status')['suspended']
            targets = call('models', include_owned=True)
            target, = [t for t in targets if model in t['name'] and t['available']]
            def preview(text):
                return call('preview', target=target['target'], text=text, limit=128, codex=False)
            blocked = preview('[local-only] private synthetic draft')
            call('confirm', ticket=blocked['ticket'], expected='TEXT_LOCAL_ONLY')
            assert call('status')['jobs'] == []
            reviewed = preview(prompt)
            job = reviewed['job']
            assert reviewed['text'] == prompt and reviewed['name'] == target['name']
            assert call('confirm', ticket=reviewed['ticket']) == {'job': job}
            assert call('receipt', ticket=reviewed['ticket']) == {'job': job}
            call('control', job=job, action='prioritize')
            call('control', job=job, action='pause')
            (tmp/'job').write_text(job)
        # A separate host may inspect the expired task, not dispatch it.
        client('paused')

    with local_service(binary, profile) as (second, call):
        assert first != second
        send(binary, profile, first, 'resume', expected='STALE_INSTANCE')
        call('suspend')
        row, = call('status')['jobs']
        assert row['id'] == job and row['phase'] == 'paused' and row['priority']
        call('control', job=job, action='resume', expected='STUDIO_QUEUE_REVIEW')
        with tunnel():
            discarded = call('preview_renewal', job=job)
            call('discard', ticket=discarded['ticket'])
            call('approve_renewal', job=job, ticket=discarded['ticket'], expected='APPROVAL_INVALID')
            fresh = call('preview_renewal', job=job)
            assert fresh['job'] == job and fresh['text'] == prompt and fresh['limit'] == 128
            assert fresh['priority'] and not fresh['codex'] and fresh['target'] == reviewed['target']
            assert fresh['ticket'] != discarded['ticket']
            assert call('approve_renewal', job=job, ticket=fresh['ticket']) == {'job': job}
            state = call('status')
            assert state['suspended'] and state['jobs'][0]['phase'] == 'queued'
            call('approve_renewal', job=job, ticket=fresh['ticket'], expected='APPROVAL_INVALID')
            call('resume')
            posted = wait_post(profile, job)
        # The address and certificate remain fixed. Only the temporary SSH
        # forwarding rule is removed, then restored for receipt-only reads.
        deadline = time.monotonic() + 55
        while True:
            state, = call('status')['jobs']
            assert state['id'] == job and state['model'] == model
            if state['phase'] != 'running':
                break
            assert time.monotonic() < deadline
            time.sleep(0.25)
        assert state['phase'] in ('unknown', 'done'), state['phase']
        interrupted = state['phase'] == 'unknown'
        if interrupted:
            call('preview_renewal', job=job, expected='APPROVAL_INVALID')
            call('answer', job=job, expected='RESULT_NOT_COMMITTED')
    with tunnel():
        with local_service(binary, profile) as (third, call):
            assert third not in (first, second)
            deadline = time.monotonic()+110
            while interrupted:
                result = call('check_device', job=job)
                assert result['job'] == job and result['phase'] in ('done','unknown')
                if result['phase'] == 'done':
                    break
                assert time.monotonic() < deadline
                time.sleep(1)
            answer = call('answer', job=job)
            assert answer['job'] == job and 'ORANGE_RECOVERY_924' in answer['answer']
            row, = call('status')['jobs']
            assert row['phase'] == 'done' and row['id'] == job
        client('cleanup')
    return dict(renewal='reviewed_once', job_retained=True, global_pause=True, daemon_instances=3,
                admitted_before_disconnect=posted, unknown_recovered=interrupted, retries=0)
