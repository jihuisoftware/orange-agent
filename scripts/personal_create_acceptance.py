"""Only approve an exact new file in the temporary workspace the driver owns."""
import hashlib
import json
import sqlite3
import uuid

from personal_edit_acceptance import require


def exercise(config, workspace, persist, invoke):
    require(config['run']['model_version'] == 'qwen-agent-test-v1' and 'skill' not in config,
            'Use the pinned small local model only')
    path = workspace / 'answer.py'
    proof = 'orange_' + uuid.uuid4().hex[:8]
    source = 'answer = "' + proof + '"'
    request = dict(path=path.name, content=source)
    require(not path.exists(), 'Expected unused test path')
    config['prompt'] = (
        'Use write_file exactly once to create answer.py. Call write_file with exactly these arguments: '
        + json.dumps(request) + '. No extra newline. After the tool result, reply done. Do not call any other tool.')
    grant = invoke('authorize-create', 'test-owner-create')
    config['creation_consent_id'] = grant['consent_id']
    persist()
    require(invoke('start')['phase'] == 'ready', 'Unable to start')
    view = invoke('step')
    require(view['phase'] == 'tools_pending' and len(view['pending']) == 1, 'Expected one proposed operation')
    pending, = view['pending']
    require(pending['request']['tool'] == 'write_file' and pending['request']['arguments'] == request,
            'Refused a different file or body')
    require(invoke('show')['pending'] == [pending], 'Review changed after reopen')
    op = pending['operation_id']
    invoke('step', expect_error=True)
    invoke('approve', op, expected_denial='Error:')
    invoke('approve-create', op, '0' * 64, expected_denial='Error:')
    invoke('step', expect_error=True)
    require(not path.exists(), 'Rejected operation created a file')
    with sqlite3.connect(config['journal']) as db:
        require(db.execute('SELECT count(*) FROM approvals WHERE operation_id=?', (op,)).fetchone()[0] == 0,
                'An invalid approval was persisted')
    invoke('approve-create', op, pending['argument_digest'])
    require(not path.exists(), 'Approval alone wrote the file')
    require(invoke('step')['phase'] == 'ready', 'Create did not commit')
    require(not path.is_symlink() and path.read_bytes() == source.encode(), 'File differs from approved contents')
    written = path.stat()
    end = invoke('step')
    require(end['phase'] == 'completed', 'Model did not terminate cleanly')
    require(invoke('show') == end and invoke('step') == end, 'Repeated dispatch on reopen')
    require(not invoke('revoke-create', grant['version'])['active'], 'Creation grant still active')
    check = path.stat()
    require((check.st_ino, check.st_mtime_ns) == (written.st_ino, written.st_mtime_ns)
            and path.read_bytes() == source.encode(), 'File changed on reopen')
    with sqlite3.connect(config['journal']) as db:
        rows = db.execute("SELECT operation_id FROM operations WHERE run_id=? AND tool_version='write_file.v1' "
                          "AND state='succeeded' AND context_applied=1", (config['run']['run_id'],)).fetchall()
    require(rows == [(op,)], 'Expected exactly one committed creation')
    return dict(result_sha256=hashlib.sha256(path.read_bytes()).hexdigest(), receipts=len(rows),
                read_only_approval_denied=True, wrong_digest_denied=True, actual_bytes_verified=True,
                no_replay_after_reopen=True, creation_revoked=True, executed_generated_code=False)
