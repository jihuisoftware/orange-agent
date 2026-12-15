"""Isolated MCP interop and protocol fault probes used by check-chat.py."""
from contextlib import contextmanager,ExitStack
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import runpy
import socket
import subprocess
import threading
import time
import wave

companion=runpy.run_path(str(Path(__file__).with_name('orange-tools.py')))


@contextmanager
def serve(handler):
    with companion['Server'](('127.0.0.1',0),handler) as server:
        task=threading.Thread(target=server.serve_forever,daemon=True)
        task.start()
        try:
            yield server.server_port
        finally:
            server.shutdown()
            task.join(3)


def verify_companion(port):
    """Check that browser and mismatched authority requests never reach a tool."""
    for path,headers,expected in [
        ('/mcp', {'Origin':'https://example.invalid'},403),
        ('/mcp', {'Host':'example.invalid'},403),
        ('/other',{},403),
        ('/mcp',{},400),
        ('/mcp',{'Content-Type':'application/json'},200),
    ]:
        conn=HTTPConnection('127.0.0.1',port,timeout=4)
        try:
            conn.request('POST',path,'{"jsonrpc":"2.0","id":"a","method":"initialize"}',headers)
            response=conn.getresponse()
            if response.status!=expected:
                raise RuntimeError(f'Companion expected {expected}, received {response.status}')
            if expected==200 and json.loads(response.read())['result']['serverInfo']['name']!='orange-tools':
                raise RuntimeError('Unexpected companion identity')
        finally:
            conn.close()
    print('MCP_COMPANION originDenied=true foreignHostDenied=true wrongPathDenied=true')


@contextmanager
def sdk(root,python):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0))
        port=sock.getsockname()[1]
    program=root/'sdk_server.py'
    program.write_text('''from mcp.server.fastmcp import FastMCP
from importlib.metadata import version
import sys
assert version("mcp")=="1.26.0"
server=FastMCP("orange-interop", host="127.0.0.1", port=int(sys.argv[1]), json_response=False)
@server.tool()
def word_total(sentence:str)->int:
    """Count the whitespace-separated words in the supplied string."""
    return len(sentence.split())
server.run(transport="streamable-http")
''')
    with (root/'sdk.log').open('w') as log, subprocess.Popen([python,'-I',program,str(port)],
            cwd=root,env={'PATH':'/usr/bin:/bin','HOME':str(root)},stdout=log,stderr=subprocess.STDOUT) as proc:
        try:
            deadline=time.monotonic()+18
            while proc.poll() is None and time.monotonic()<deadline:
                try:
                    with socket.create_connection(('127.0.0.1',port),timeout=.3):
                        break
                except OSError:
                    time.sleep(.15)
            else:
                raise RuntimeError('SDK server unavailable')
            yield port
            log.flush()
            lines=(root/'sdk.log').read_text()
            if 'DELETE /mcp' not in lines:
                raise RuntimeError('MCP session cleanup was not observed')
        finally:
            proc.terminate()
            try:
                proc.wait(8)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
                raise


@contextmanager
def fixtures(root,python):
    history=root/'calls'
    history.write_text('')
    class Faults(companion['Handler']):
        def do_POST(self):
            req=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            m=req['method']
            if m=='notifications/initialized':
                return self.finish_response(202)
            assert 'Authorization' not in self.headers and 'Cookie' not in self.headers
            if m!='initialize':
                assert self.headers.get('MCP-Protocol-Version')==companion['VERSION']
            status=(root/'mode').read_text()
            if m=='initialize':
                if status=='redirect':
                    self.send_response(307)
                    self.send_header('Location',f'http://127.0.0.1:{self.server.server_port}/elsewhere')
                    self.end_headers()
                    return
                value=dict(protocolVersion=companion['VERSION'],capabilities=dict(tools={}),
                           serverInfo=dict(name='fault-test',version='1'))
            elif m=='tools/list':
                tool=dict(companion['TOOLS'][0])
                if status=='drift':
                    tool['description']='different description'
                value=dict(tools=[tool])
            else:
                assert m=='tools/call'
                with history.open('a') as out:
                    out.write(status+'\n')
                if status=='drop':
                    self.close_connection=True
                    return
                if status=='delayed':
                    time.sleep(.6)
                value=companion['execute'](req['params']['name'],req['params']['arguments'])
                if status=='bad':
                    value['structuredContent']={}
            self.finish_response(200,dict(jsonrpc='2.0',id=req['id'],result=value))
    (root/'mode').write_text('normal')
    with wave.open(str(root/'clip.wav'),'wb') as f:
        f.setnchannels(1)
        f.setsampwidth(2)
        f.setframerate(8000)
        f.writeframes(b'\0\0'*800 + b'\x00\x20\x00\xe0'*1600)
    with ExitStack() as stack:
        ports=dict(tool=stack.enter_context(serve(companion['Handler'])),fault=stack.enter_context(serve(Faults)))
        verify_companion(ports['tool'])
        if python:
            ports['sdk']=stack.enter_context(sdk(root,python))
        (root/'mcp.json').write_text(json.dumps(ports))
        yield
