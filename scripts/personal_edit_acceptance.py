"""Small-model editing in an owned, temporary workspace. No 7B skill override."""
import hashlib
import json
import sqlite3
import uuid


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def exercise(config, workspace, persist, invoke):
    require('skill' not in config and config['run']['model_version'] == 'qwen-agent-test-v1',
            'Only the ordinary local Agent with the test model is eligible')
    path = workspace / 'note.txt'
    original = b'status=before\nproof=preserve-this-second-line\n'
    path.write_bytes(original)
    wanted = original.replace(b'status=before', b'status=after')
    before = hashlib.sha256(original).hexdigest()
    after = hashlib.sha256(wanted).hexdigest()
    request = dict(path=path.name, expected_sha256=before,
                   patch='@@ -1 +1 @@\n-status=before\n+status=after\n')
    config['prompt'] = (
        'Use the apply_patch tool to change the first line in note.txt. Call apply_patch exactly once '
        'using these exact arguments: ' + json.dumps(request) +
        '. Wait for the tool result. Once the tool succeeds, reply only with the new first line '
        'from the patch (including the equals sign). Do not repeat the response data or call other tools.')
    config['run']['max_output_tokens'] = 512
    consent = invoke('authorize-edit', 'user-approved-test-workspace')
    config['editing_consent_id'] = consent['consent_id']
    persist()
    require(invoke('start')['phase'] == 'ready', 'Unable to start local run')
    view = invoke('step')
    require(view['phase'] == 'tools_pending' and len(view['pending']) == 1,
            'No unique pending operation: ' + str((view['phase'], view.get('failure'))))
    pending, = view['pending']
    proposed = pending['request']
    require(proposed['tool'] == 'apply_patch' and proposed['arguments'] == request,
            'Refused unexpected proposal, mismatched fields: ' +
            str([key for key, value in request.items() if proposed['arguments'].get(key) != value]))
    op = pending['operation_id']
    invoke('step', expect_error=True)
    preview = invoke('preview-edit', op)
    require(preview == invoke('preview-edit', op), 'Preview changed after reopen')
    require(preview['preview']['original_sha256'] == before and preview['preview']['result_sha256'] == after,
            'Preview disagrees with the owned test file')
    invoke('approve-edit', op, '0' * 64, expected_denial='Error:')
    invoke('step', expect_error=True)
    require(path.read_bytes() == original, 'Rejected edit had an effect')
    invoke('approve-edit', op, preview['preview_digest'])
    require(path.read_bytes() == original, 'Approval alone changed the file')
    require(invoke('step')['phase'] == 'ready', 'Edit did not commit')
    require(path.read_bytes() == wanted, 'Unexpected file content')
    written = path.stat()
    edit_end = invoke('step')
    require(edit_end['phase'] == 'completed', 'Edit did not terminate cleanly')
    require(invoke('show') == edit_end and invoke('step') == edit_end, 'Edit replay on reopen')
    edit_id = config['run']['run_id']
    # The response after a tool call isn't the file. Independently read the file
    # using the source-grounded template after revoking all edit authority.
    require(not invoke('revoke-edit', consent['version'])['active'], 'Could not withdraw edit access')
    del config['editing_consent_id']
    config['run']['run_id'] = uuid.uuid4().hex
    config['skill'] = next(v['pin'] for v in invoke('skills') if v['pin']['id'] == 'orange.source-question')
    config.update(verbatim_read_path=path.name,
                  prompt='Call read_file using exactly {"path":"note.txt"}. Omit optional fields. '
                         'Return the exact complete contents of note.txt without commentary.')
    persist()
    config['skill_activation_revision'] = invoke('enable-skill', '0')['revision']
    persist()
    require(invoke('start')['phase'] == 'ready', 'Readback not ready')
    view = invoke('step')
    require(view['phase'] == 'tools_pending' and len(view['pending']) == 1, 'Missing read approval')
    read, = view['pending']
    # WorkspaceRequest serializes each absent range/hash as null.
    entire = dict(path=path.name, start_byte=None, max_bytes=None, start_line=None,
                  end_line=None, expected_sha256=None)
    require(read['request']['tool'] == 'read_file' and read['request']['arguments'] == entire,
            'Refused unexpected readback tool or arguments')
    invoke('step', expect_error=True)
    invoke('approve', read['operation_id'])
    end = invoke('step')
    for _ in range(3):
        if end['phase'] != 'ready':
            break
        end = invoke('step')
    require(end['phase'] == 'completed' and 'status=after' in (end.get('final_text') or ''),
            'Missing final confirmation after commit: ' + end['phase'])
    require(wanted.decode().rstrip('\n') in end['final_text'], 'Approved readback differs from edited file')
    require(invoke('show') == end and invoke('step') == end, 'Readback changed on reopen')
    reread = path.stat()
    require((written.st_ino, written.st_mtime_ns) == (reread.st_ino, reread.st_mtime_ns)
            and path.read_bytes() == wanted, 'A second write occurred')
    with sqlite3.connect(config['journal']) as db:
        receipts = db.execute("SELECT operation_id,result_json FROM operations WHERE run_id=? "
                              "AND tool_version='apply_patch.v1' AND state='succeeded' AND context_applied=1",
                              (edit_id,)).fetchall()
    require(len(receipts) == 1 and receipts[0][0] == op, 'Missing or duplicated edit receipt')
    saved = json.loads(receipts[0][1])
    backup = (workspace / saved['retained_original']).resolve()
    require(backup.is_relative_to(workspace) and backup.read_bytes() == original, 'Retained original mismatch')
    return dict(before=before, after=after, receipts=len(receipts), rejected_wrong_digest=True,
                no_replay_after_reopen=True, input='exact patch with known digest, no skill',
                separate_process_per_command=True, readback_approved=True, edit_revoked=True,
                verified_complete_file=True,
                untrusted_edit_reply_contained_status='status=after' in (edit_end.get('final_text') or ''))
