"""Local-only tests of the developer upgrade guard. Never use systemd or the operator profile."""
import hashlib
from pathlib import Path
import runpy
import sqlite3
import tempfile
import unittest


class OptIn(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.live, self.target = self.base/'live', self.base/'next'
        for root in (self.live, self.target):
            root.mkdir(mode=0o700)
            for name in ('node','linux-node.py'):
                (root/name).write_bytes(name.encode())
        guard = runpy.run_path(str(Path(__file__).with_name('dev-host.py')))
        self.check = guard['check_optional_access']
        self.idle = guard['idle']
        self.check.__globals__['LIVE'] = self.live
        self.status = dict(pool=False, workspaces=False, quarantined=False)
        self.pin = hashlib.sha256(b'node').hexdigest().encode()

    def test_unchanged_node_preserves_exact_optional_grants_only(self):
        for name in ('workspaces','pool'):
            flag=self.live/('allow-'+name)
            flag.write_bytes(self.pin)
            flag.chmod(0o600)
            with self.assertRaises(RuntimeError):
                self.check(self.target,self.status)
            self.status[name]=True
            self.assertTrue(self.check(self.target,self.status))
            for filename in ('node','linux-node.py'):
                file=self.target/filename
                file.write_bytes(b'changed')
                with self.assertRaises(RuntimeError):
                    self.check(self.target,self.status)
                self.assertEqual(flag.read_bytes(),self.pin)
                file.write_bytes(filename.encode())
            flag.write_bytes(b'0'*64)
            with self.assertRaises(RuntimeError):
                self.check(self.target,self.status)
            flag.write_bytes(self.pin)
            flag.chmod(0o644)
            with self.assertRaises(RuntimeError):
                self.check(self.target,self.status)
            flag.chmod(0o600)

    def test_retained_workspace_always_blocks_switch(self):
        state=self.live/'state'
        state.mkdir()
        with sqlite3.connect(state/'node.sqlite') as c:
            c.executescript("CREATE TABLE workspaces(state,manifest,output); CREATE TABLE workspace_parts(body);")
            for row in [('queued',None,None),('completed',None,'result'),('uploading','manifest',None)]:
                c.execute('INSERT INTO workspaces VALUES(?,?,?)',row)
                c.commit()
                with self.assertRaises(RuntimeError):
                    self.idle(self.status)
                c.execute('DELETE FROM workspaces')
            c.execute("INSERT INTO workspace_parts VALUES('part')")
            c.commit()
            with self.assertRaises(RuntimeError):
                self.idle(self.status)
            c.execute('DELETE FROM workspace_parts')
            c.commit()
            self.idle(self.status)


if __name__=='__main__':
    unittest.main()
