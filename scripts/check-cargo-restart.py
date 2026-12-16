"""Disposable, loopback-only Linux node. Stop and reopen only this test's private state."""
import json
import os
from pathlib import Path
import re
import runpy
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time


def run(pin, mode):
    kit = Path.cwd()
    if (not __debug__ or os.getuid() == 0 or sys.stdout.isatty() or
            not re.fullmatch(r'/var/tmp/oa-project\.[A-Za-z0-9]+/kit', str(kit)) or
            kit.parent.stat().st_uid != os.getuid() or kit.parent.stat().st_mode & 0o077 or
            not re.fullmatch('[a-f0-9]{64}', pin) or mode not in ('passed','revoked')):
        raise ValueError('Private test kit, fixed profile and unprivileged user required')
    os.umask(0o077)
    signal.alarm(220)
    node = kit/'node'
    run_node = runpy.run_path(str(kit/'scripts/check-scheduled-node.py'))['running']
    settings = json.loads((Path.home()/'.local/share/orange-personal/config.json').read_bytes())
    settings.update(bind='127.0.0.1:0', allow_private_lan=False)
    with tempfile.TemporaryDirectory(prefix='oa-utilities-') as name:
        root = Path(name)
        def start(prior=None):
            return run_node(node, root, settings, prior, workspaces=True, cargo=(kit/'cargo-vm',pin))
        def row():
            with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                item, = db.execute('SELECT id,proof,state,sha FROM workspaces').fetchall()
                return item
        def status():
            return json.loads(subprocess.check_output([node,'--control',root,'status'],timeout=8))
        with start() as (offer,_):
            print(json.dumps(offer),flush=True)
            if sys.stdin.readline().strip()!='offline':
                raise ValueError('Transfer not completed')
            original = row()
            assert original[2:]==('queued',None)
        assert row()==original
        with start(offer):
            end = time.monotonic()+70
            active = False
            while time.monotonic()<end:
                item = row()
                assert item[:2]==original[:2]
                phase,digest = item[2:]
                if phase=='running':
                    active=True
                    if mode=='revoked' and status()['workspace_active']:
                        break
                elif phase=='completed':
                    break
                else:
                    assert phase=='queued' and not active
                time.sleep(.12)
            assert active
            if mode=='passed':
                assert phase=='completed' and digest
            else:
                assert phase=='running' and digest is None
            print(json.dumps(dict(sha=digest,restarted=True,same_order=True,phase=phase)),flush=True)
            assert sys.stdin.readline().strip()=='verify'
            for _ in range(80):
                if not status()['workspace_active']:
                    break
                time.sleep(.12)
            final=status()
            assert not final['workspace_active'] and not final['quarantined']
        # The third start must not recover deleted payloads or resurrect a lease.
        with start(offer):
            with sqlite3.connect((root/'node.sqlite').as_uri()+'?mode=ro',uri=True) as db:
                assert row()==(*original[:2],'deleted',None)
                assert db.execute('SELECT lease,manifest,output FROM workspaces').fetchall()==[(None,None,None)]
                assert db.execute('SELECT count(*) FROM workspace_parts').fetchone()==(0,)
                assert db.execute('SELECT revoked FROM peers').fetchall()==[(1,)]
            assert not status()['workspace_active']
        print('purged',flush=True)


if __name__=='__main__':
    run(*sys.argv[1:])
