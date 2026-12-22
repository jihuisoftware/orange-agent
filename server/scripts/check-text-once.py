"""No network: validate one-shot approval, expiry, lost replies and receipt binding."""
import json
from pathlib import Path
import runpy
import tempfile
import time
import unittest
from unittest.mock import patch

M = runpy.run_path(str(Path(__file__).resolve().parents[1]/'distribution/personal/text-once.py'))


class Once(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.calls = []
        self.q = dict(id='one', peer='personal', device='owner', text='approved',
                      expires=int(time.time())+100, model_sha256=M['MODEL'], backend='nvidia-llama.cpp')
        self.approval = M['digest'](M['wire']([M['PROTOCOL'], self.q]))
        self.job = dict(phase='review', question=self.q, approval=self.approval,
                        offer=dict(code='test-fixture'), key='unit')

    def send(self, job, method, path, data=None, **kwargs):
        self.calls.append((method,path))
        if path == 'pair':
            return dict(peer='personal', device='owner', protocol=M['PROTOCOL'],
                        model_sha256=M['MODEL'], backend='nvidia-llama.cpp')
        if path == 'tasks':
            raise TimeoutError()
        return dict(id='one', peer='personal',device='owner',approval=self.approval,
                    phase='completed', result='recovered')

    def test_lost_reply_only_reads(self):
        with patch.dict(M['submit'].__globals__, request=self.send):
            with self.assertRaises(TimeoutError):
                M['submit'](self.root,self.job,self.approval)
            saved = json.loads((self.root/'job.json').read_text())
            self.assertEqual(saved['phase'],'unconfirmed')
            with self.assertRaises(ValueError):
                M['submit'](self.root,saved,self.approval)
            self.assertEqual(M['inspect'](saved)['result'],'recovered')
        self.assertEqual(self.calls,[('POST','pair'),('POST','tasks'),('GET','tasks/one')])

    def test_changed_question_cannot_pair(self):
        self.q['text']='not approved'
        with patch.dict(M['submit'].__globals__,request=self.send),self.assertRaises(ValueError):
            M['submit'](self.root,self.job,self.approval)
        self.assertEqual(self.calls,[])

    def test_expired_or_wrong_destination(self):
        with patch.object(time,'time',return_value=self.q['expires']),patch.dict(M['submit'].__globals__,request=self.send),self.assertRaises(ValueError):
            M['submit'](self.root,self.job,self.approval)
        self.assertEqual(self.calls,[])
        with self.assertRaises(ValueError):
            M['check_endpoint']({},'https://8.8.8.8:8443','no')
        with patch.dict(M['inspect'].__globals__, request=lambda *args,**kwargs:dict(id="wrong", device="owner", peer="personal", approval=self.approval)),self.assertRaises(ValueError):
            M['inspect'](self.job)


if __name__=='__main__':
    unittest.main()
