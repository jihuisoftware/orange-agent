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
        for name in ('pair-ui','pair-api'):
            ports[name]=stack.enter_context(paired_terminal(root,name))
        if python:
            ports['sdk']=stack.enter_context(sdk(root,python))
        (root/'mcp.json').write_text(json.dumps(ports))
        yield


@contextmanager
def paired_terminal(root,name,port=0,*,data_dir='client'):
    """Run the actual CLI in a private PTY. Pass the one-time code via a FIFO only."""
    import pty
    import select
    import sys
    from pathlib import Path
    entry=Path(os.environ.get('ORANGE_TOOLS_TEST_SCRIPT',Path(__file__).with_name('orange-tools.py')))
    if entry.read_bytes()!=Path(__file__).with_name('orange-tools.py').read_bytes():
        raise ValueError('Packaged companion differs from current source')
    fifo=root/name
    os.mkfifo(fifo,mode=0o600)
    master,slave=pty.openpty()
    with os.fdopen(master,'rb',buffering=0) as terminal,os.fdopen(slave,'wb',buffering=0) as output, \
         os.fdopen(os.open(fifo,os.O_RDWR|os.O_NONBLOCK),'wb',buffering=0) as channel, \
         subprocess.Popen([sys.executable,'-I',str(entry),'--port',str(port)],stdin=subprocess.DEVNULL,stdout=output,
                          stderr=subprocess.DEVNULL,env={'PATH':'/usr/bin:/bin'},cwd=root) as proc:
        try:
            data=b''
            while b'ot2.' not in data or not data.endswith(b'\n'):
                if proc.poll() is not None or len(data)>2048 or not select.select([terminal],[],[],12)[0]:
                    raise RuntimeError('No pairing prompt')
                data+=terminal.read(512)
            code,=[row for row in data.splitlines() if row.startswith(b'ot2.')]
            assert 80<=len(code)<=128 and channel.write(code)==len(code)
            current=int(code.split(b'.')[1])
            if name=='pair-api':
                import signal
                from concurrent.futures import ThreadPoolExecutor
                finished=threading.Event()
                def rotate():
                    while not finished.wait(.04):
                        if not (root/'restart-tools').exists():continue
                        proc.send_signal(signal.SIGINT)
                        assert proc.wait(timeout=6)==0
                        with paired_terminal(root,'pair-again',current) as bound:
                            assert bound==current
                            (root/'new-terminal').touch()
                            assert finished.wait(30)
                        return
                with ThreadPoolExecutor(max_workers=1) as pool:
                    second=pool.submit(rotate)
                    try:yield current
                    finally:finished.set()
                    second.result(timeout=16)
            else:
                yield current
            assert proc.wait(timeout=8)==0
            dbs=0
            for item in (root/data_dir).rglob('*'):
                if item.is_file() and not item.is_symlink():
                    content=item.read_bytes()
                    assert code not in content and code.split(b'.')[-1] not in content and b'paired-only-marker' not in content
                    dbs+=int('.sqlite' in item.name)
            assert dbs>0
            print('MCP_PRIVATE',name,'closed=true persistedMarkers=0 databases='+str(dbs))
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=8)
            fifo.unlink()
