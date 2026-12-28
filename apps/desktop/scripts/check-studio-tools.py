"""Run the local companion against an isolated profile, never a configured endpoint."""
from pathlib import Path
from subprocess import run
import argparse
import json
import sqlite3
from contextlib import closing
import tempfile
import time

from environment import APP, ROOT, tool_environment
from extensions_fixture import companion, serve


def verify_flow_journal(root):
    db, = (root / 'client').rglob('personal-jobs.sqlite')
    with closing(sqlite3.connect(db.as_uri() + '?mode=ro', uri=True)) as conn:
        # The previous test deleted its own session. Only the workbench's
        # completed workflow and unapproved copy should remain.
        row, = conn.execute(
            "SELECT project,session,source,state,record FROM studio_extension_flows_v1 WHERE state='completed'")
        copy, = conn.execute(
            "SELECT session,state,record FROM studio_extension_flows_v1 WHERE state!='completed'")
        if conn.execute('SELECT count(*) FROM studio_flow_summary_v1').fetchone()[0]:
            raise RuntimeError('deleted session left a summary commitment')
        project, session, source, state, record = row
        data = json.loads(record)
        if not session or not project or len(source) != 64 or state != 'completed':
            raise RuntimeError('flow receipt is not scoped and complete')
        if (copy[:2] != (session, 'ready') or json.loads(copy[2])['calls'] or 'temporary copy' in copy[2]):
            raise RuntimeError('copy exposed content or carried over authority')
        calls = list(conn.execute(
            'SELECT id,project,session,state,pin FROM extension_calls_v1 ORDER BY rowid'))
        if (len(calls) != 2 or data['completed'] != 2 or
                data['calls'] != [r[0] for r in calls] or
                any(r[1:4] != (project, session, 'completed') for r in calls) or
                [item['pin'] for item in data['steps']] != [r[4] for r in calls]):
            raise RuntimeError('orphan or conflicting call')
        if (set(data) != {'id', 'steps', 'completed', 'state', 'calls', 'created_unix',
                          'skill_digest', 'skill_revision'} or
                any(set(step) != {'name', 'field', 'revision', 'pin'} for step in data['steps']) or
                any(word in record for word in ('item,qty', 'orange,42', '第 2 列缺', 'UTF-8 共'))):
            raise RuntimeError('unexpected stored material in flow')
    print('FLOW_DB scoped=2 linked_calls=2 deleted_scope_rows=0 raw_arguments=0 raw_outputs=0')


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument('--flows', action='store_true')
    flows = cli.parse_args().flows
    env, tools = tool_environment()
    lib = ROOT / 'target/debug/liborange_desktop_bridge.dylib'
    if not lib.is_file():
        raise SystemExit('Build the locked desktop bridge first')
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='oa-tools-') as directory:
        root = Path(directory)
        receipts = root / 'count'
        receipts.write_text('')

        class Probe(companion['Handler']):
            def finish_response(self, status, payload=None):
                # Count real tool executions. Hold or drop the reply only after
                # the companion has produced its result, not during discovery.
                if payload and 'content' in payload.get('result', {}):
                    with receipts.open('a') as log:
                        log.write('1')
                    if (root / 'drop').exists():
                        self.close_connection = True
                        return
                    deadline = time.monotonic() + 4
                    while (root / 'hold').exists() and time.monotonic() < deadline:
                        time.sleep(.01)
                super().finish_response(status, payload)

        with serve(Probe) as port:
            env.update(ORANGE_GOAL_BRIDGE=str(lib), ORANGE_TOOL_TEST=directory,
                       ORANGE_TOOL_PORT=str(port))
            run([tools['flutter'], '--no-version-check', '--suppress-analytics', 'test',
                 '--no-pub', '--reporter', 'expanded', '--concurrency=1',
                 'acceptance/tool_flow_test.dart' if flows else 'acceptance/studio_tools_test.dart'],
                cwd=APP, env=env, check=True, timeout=150)
        if receipts.read_text() != ('1111111111' if flows else '1111'):
            raise RuntimeError('unexpected dispatch count')
        if flows:
            verify_flow_journal(root)
            print('TOOL_FLOWS local_companion=10 cross_scope=0 replay=0 model=0')
        else:
            print('STUDIO_TOOLS local_companion=4 cross_scope=0 replay=0 model=0')


if __name__ == '__main__':
    main()
