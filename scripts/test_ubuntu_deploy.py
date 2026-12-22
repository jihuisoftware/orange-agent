"""Isolated activation test. The service and health probe are local stand-ins."""
from pathlib import Path
import importlib.util
import sqlite3
import runpy
import sys
import tempfile
import unittest
from unittest.mock import patch

source=Path(__file__).resolve().parents[1]/'server'
spec=importlib.util.spec_from_file_location("dev_host",source/'distribution/personal/dev-host.py')
host=importlib.util.module_from_spec(spec)
spec.loader.exec_module(host)


dev=runpy.run_path(str(Path(__file__).with_name('ubuntu_deploy.py')))


class Deployment(unittest.TestCase):
    def setUp(self):
        temporary=tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root=Path(temporary.name).resolve()
        host.ROOT=root/'dev'
        host.LIVE=root/'live'
        host.SRC=root/'src'
        host.RELEASES=host.ROOT/'releases'
        host.CURRENT=host.ROOT/'current'
        host.PREVIOUS=host.ROOT/'previous'
        host.PENDING=host.ROOT/'switch.json'
        state=host.LIVE/'state'
        for path in [host.ROOT,host.LIVE,state,host.RELEASES]:
            path.mkdir(mode=0o700)
        (host.SRC/'server').mkdir(parents=True)
        (host.SRC/'server/distribution').symlink_to(source/'distribution')
        (state/'node.lock').touch(0o600)
        for name,sql in [('node','create table tasks(state text)'),('broker',"create table slots(state text);insert into slots values('idle')")]:
            db=sqlite3.connect(state/(name+'.sqlite'))
            db.executescript(sql)
            db.close()
        self.old='a'*64
        self.new='b'*64
        for key in [self.old,self.new]:
            folder=host.RELEASES/key
            folder.mkdir()
            for f in [host.NODE,host.ENTRY]:
                host.write(folder/f,key.encode())
                if key==self.old:
                    host.write(host.LIVE/f,key.encode())
            host.save(folder/'manifest.json',dict(id=key,files=host.inventory(folder)))
        host.link(host.CURRENT,self.old)
        host.write(host.LIVE/'config.json',b'{}')
        self.state=dict(active=None,paused=False,quarantined=False,device='local',endpoint='private',backend='nvidia-llama.cpp',peers=['owner'])
        self.actions=[]
        self.fail=False
        def service(action):
            self.actions.append(action)
            if action=='start' and self.fail and (host.LIVE/host.NODE).read_text()==self.new:
                raise RuntimeError('injected startup failure')
        def control(command):
            self.state['paused']=command=='pause'
        for attr,method in [('service',service),('health',lambda: dict(self.state)),('control',control),
                            ('menu',lambda *a: None),('report',lambda *a: None)]:
            fixture=patch.object(host,attr,method)
            fixture.start()
            self.addCleanup(fixture.stop)

    def start_current(self):
        with patch.object(runpy,'run_path',return_value=vars(host)), patch.object(sys,'argv',['-c','dev-host.py']):
            exec(dev['START_NODE'],{})

    def test_start_installed_without_resuming_or_switching(self):
        self.state['paused']=True
        self.start_current()
        self.assertEqual(self.actions,['start'])
        self.assertTrue(self.state['paused'])
        self.assertEqual(host.read_pointer(host.CURRENT),self.old)

    def test_start_refuses_pending_or_changed_install(self):
        host.PENDING.touch()
        with self.assertRaisesRegex(RuntimeError,'pending'):
            self.start_current()
        host.PENDING.unlink()
        (host.LIVE/host.NODE).write_bytes(b'changed')
        with self.assertRaisesRegex(RuntimeError,'differs'):
            self.start_current()
        self.assertEqual(self.actions,[])

    def test_switch_repeat_rollback(self):
        host.activate(self.new)
        host.activate(self.new)
        self.assertEqual(self.actions,['stop','start'])
        host.rollback()
        host.exact(host.checked(self.old))
        self.assertEqual(host.read_pointer(host.CURRENT),self.old)
        self.assertFalse(self.state['paused'])

    def test_bad_start_restores_both_files(self):
        self.fail=True
        with self.assertRaisesRegex(RuntimeError,'injected'):
            host.activate(self.new)
        host.exact(host.checked(self.old))
        self.assertFalse(host.PENDING.exists())
        self.assertFalse(self.state['paused'])

    def test_busy_rejected_without_stop(self):
        self.state['active']='running'
        with self.assertRaisesRegex(RuntimeError,'active'):
            host.activate(self.new)
        self.assertEqual(self.actions,[])


if __name__=='__main__':
    unittest.main()
