"""Local transport acceptance. No secrets on CLI, stdout, environment or in a fixture file."""
import base64
import hashlib
from http.client import HTTPConnection,HTTPSConnection
import json
import os
from pathlib import Path
import runpy
import ssl
import threading
import time
import unittest

tool=runpy.run_path(str(Path(__file__).with_name('orange-tools.py')))


class Pairing(unittest.TestCase):
    def test_lifetime(self):
        s=tool['Session']()
        s.deadline=time.monotonic()-1
        self.assertFalse(s.authorized(['Bearer '+s.secret],pair=True))
        s=tool['Session']()
        auth='Bearer '+s.redeem()
        self.assertTrue(s.authorized([auth]))
        self.assertFalse(s.authorized([auth,auth]))
        s.deadline=time.monotonic()-1
        self.assertFalse(s.authorized([auth]))
        s.revoke()
        self.assertIsNone(s.token)
        self.assertIsNone(s.secret)

    def test_live_transport(self):
        ready=threading.Event()
        prompt=[]
        def show(code):
            prompt.append(code)
            ready.set()
        server=threading.Thread(target=tool['serve_paired'],args=(0,show),daemon=True)
        server.start()
        self.assertTrue(ready.wait(18))
        _,service,bootstrap,digest,key=prompt.pop().split('.')
        def certificate(headers):
            channel=HTTPConnection('127.0.0.1',int(bootstrap),timeout=3)
            try:
                channel.request('GET','/certificate',headers=headers)
                response=channel.getresponse()
                return response.status,response.read()
            finally:
                channel.close()
        self.assertEqual(certificate({'Origin':'https://example.invalid'})[0],403)
        self.assertEqual(certificate({'Authorization':'Bearer fake'})[0],403)
        status,der=certificate({})
        self.assertEqual(status,200)
        self.assertTrue(base64.urlsafe_b64encode(hashlib.sha256(der).digest()).decode().rstrip('=')==digest)
        ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.load_verify_locations(cadata=der)
        def post(path,token=None,body=b'',**headers):
            channel=HTTPSConnection('127.0.0.1',int(service),context=ctx,timeout=4)
            try:
                if token:headers['Authorization']='Bearer '+token
                headers['Content-Type']='application/json'
                channel.request('POST',path,body,headers)
                response=channel.getresponse()
                self.assertEqual(response.getheader('Cache-Control'),'no-store')
                return response.status,response.read()
            finally:
                channel.close()
        self.assertEqual(post('/pair')[0],401)
        self.assertEqual(post('/pair','wrong')[0],401)
        self.assertEqual(post('/pair',key,Origin='http://localhost')[0],403)
        self.assertEqual(post('/pair',key,Host='example.invalid')[0],403)
        self.assertEqual(post('/pair',key,b'x')[0],400)
        self.assertEqual(post('/mcp',key)[0],401)
        status,reply=post('/pair',key)
        self.assertEqual(status,200)
        auth=json.loads(reply)['token']
        self.assertNotEqual(len(key),len(auth))
        self.assertEqual(post('/pair',key)[0],401)
        self.assertEqual(post('/check',auth)[0],204)
        self.assertEqual(post('/revoke',key)[0],401)
        payload=b'{"jsonrpc":"2.0","method":"initialize","id":"1"}'
        for credential in (None,key,auth+'-'):
            self.assertEqual(post('/mcp',credential,payload)[0],401)
        status,reply=post('/mcp',auth,payload)
        self.assertEqual(status,200)
        self.assertEqual(json.loads(reply)['result']['serverInfo']['name'],'orange-tools-paired')
        self.assertFalse(auth.encode() in reply or key.encode() in reply)
        self.assertEqual(post('/revoke',auth)[0],204)
        server.join(5)
        self.assertFalse(server.is_alive())
        with self.assertRaises(OSError):
            post('/check',auth)


if __name__=='__main__':
    os.umask(0o077)
    unittest.main()
