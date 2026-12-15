"""Test the actual two pinned binaries in an isolated, offline installation."""
import os
import sqlite3
from pathlib import Path
import runpy
import tarfile
import tempfile
import subprocess
import sys
import fcntl

ROOT=Path(__file__).resolve().parents[1]


def refused(call):
    try:
        call()
    except (ValueError,BlockingIOError):
        return
    raise AssertionError('expected refusal')


if __name__=='__main__':
    if not __debug__:
        raise RuntimeError('assertions required')
    os.umask(0o077)
    switch=runpy.run_path(str(ROOT/'distribution/personal/switch-node.py'))['switch']
    with tempfile.TemporaryDirectory(dir='/private/tmp' if sys.platform=='darwin' else '/tmp') as d:
        kit=Path(d)/'new'
        kit.mkdir()
        root=Path(d)/'old'
        state=root/'state'
        state.mkdir(parents=True)
        (state/'node.lock').touch()
        with tarfile.open(sys.argv[1]) as old:
            (root/'node').write_bytes(old.extractfile('node').read())
        (root/'linux-node.py').write_bytes(subprocess.check_output(['git','show','6ddba19:distribution/personal/linux-node.py'],cwd=ROOT))
        (kit/'node').write_bytes(Path(sys.argv[2]).read_bytes())
        (kit/'linux-node.py').write_bytes((ROOT/'distribution/personal/linux-node.py').read_bytes())
        with sqlite3.connect(state/'node.sqlite') as db:
            db.executescript('CREATE TABLE tasks(state TEXT); CREATE TABLE scheduled_runs(state TEXT,plan TEXT,answer TEXT);')
        with sqlite3.connect(state/'broker.sqlite') as db:
            db.executescript("CREATE TABLE slots(state TEXT); INSERT INTO slots VALUES('idle');")
        with (state/'node.lock').open('rb') as f:
            fcntl.flock(f,fcntl.LOCK_EX)
            refused(lambda:switch(root,kit,'upgrade'))
        switch(root,kit,'upgrade')
        switch(root,kit,'upgrade')
        with sqlite3.connect(state/'node.sqlite') as db:
            db.execute("INSERT INTO scheduled_runs VALUES('queued','example',NULL)")
        refused(lambda:switch(root,kit,'rollback'))
        with sqlite3.connect(state/'node.sqlite') as db:
            db.execute("UPDATE scheduled_runs SET state='completed',plan=NULL,answer='retained'")
        refused(lambda:switch(root,kit,'rollback'))
        with sqlite3.connect(state/'node.sqlite') as db:
            db.execute("UPDATE scheduled_runs SET state='deleted',answer=NULL")
        switch(root,kit,'rollback')
        assert (root/'node').read_bytes()==(root/'rollback-6ab6945/node').read_bytes()
        # An interrupted pair of replacements can be completed from the verified backup.
        (root/'node').write_bytes((kit/'node').read_bytes())
        switch(root,kit,'upgrade')
        switch(root,kit,'rollback')
        with sqlite3.connect(state/'broker.sqlite') as db:
            db.execute("UPDATE slots SET state='quarantined'")
        refused(lambda:switch(root,kit,'upgrade'))
        print('PASS offline upgrade, interrupted switch recovery, rollback and live/pending/retained/quarantine refusal')
