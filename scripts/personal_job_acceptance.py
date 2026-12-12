"""Verify desktop job recovery after forced exit of one owned native test child."""
import contextlib
import http.client
import json
import os
from pathlib import Path
import re
import selectors
import signal
import sqlite3
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

from environment import ROOT, APP, tool_environment

READ="/api/v1/automation/job-recovery"


@contextlib.contextmanager
def relay(api, tls, calls):
    origin=urlsplit(api)
    if origin.scheme!="http" or origin.hostname!="127.0.0.1" or not origin.port:
        raise ValueError("Expected the local development user API")
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def do_GET(self):
            if self.path!=READ and not re.fullmatch(READ+r"/owners/[0-9a-f-]{36}/jobs/[0-9a-f-]{36}",self.path):
                self.send_error(404)
                return
            c=http.client.HTTPConnection(origin.hostname,origin.port,timeout=10)
            try:
                c.request("GET",self.path,headers={"Authorization":self.headers.get("Authorization","")})
                r=c.getresponse()
                calls.append((self.path,r.status))
                raw=r.read(65537)
                self.send_response(r.status)
                self.send_header("Content-Length",str(len(raw)))
                for name,value in r.getheaders():
                    if name.lower() in ("content-type","x-orange-job-version","cache-control"):
                        self.send_header(name,value)
                self.end_headers()
                self.wfile.write(raw)
            finally:
                c.close()
    with ThreadingHTTPServer(("127.0.0.1",43122),Handler) as server:
        ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(tls/"cert.pem",tls/"key.pem")
        server.socket=ctx.wrap_socket(server.socket,server_side=True)
        worker=threading.Thread(target=server.serve_forever,daemon=True)
        worker.start()
        try:yield
        finally:server.shutdown();worker.join(5)


def qualify(api,job,credential,other,revoke,sql,*,target=None,bridge=None):
    env,tools=tool_environment()
    env.update(CARGO_NET_OFFLINE="true",CARGO_BUILD_JOBS="1",CARGO_INCREMENTAL="0",
               CARGO_PROFILE_DEV_DEBUG="0",CARGO_PROFILE_TEST_DEBUG="0")
    target=(target or ROOT/"target").resolve(strict=True)/"debug"
    probe=target/"examples/personal-job-probe"
    library=bridge.resolve(strict=True) if bridge else target/"liborange_desktop_bridge.dylib"
    if not probe.is_file() or not library.is_file():
        raise RuntimeError("Build the personal job probe and current desktop bridge first")
    calls=[]
    with tempfile.TemporaryDirectory(prefix="orange-job-reopen-") as folder:
        tmp=Path(folder).resolve()
        host=tmp/"host"
        host.mkdir(mode=0o700)
        tls=tmp/"tls"
        subprocess.run([sys.executable,ROOT/"scripts/prepare-personal-account-dev-tls.py","--output",tls],check=True)
        ca=(tls/"ca.pem").read_text()
        def query(key,explicit=None,crash=False):
            payload=json.dumps(dict(data=str(host),certificate=ca,credential=key,job=explicit,hold_after_save=crash))+"\n"
            with subprocess.Popen([probe],env=env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as child:
                try:
                    child.stdin.write(payload)
                    child.stdin.flush()
                    with selectors.DefaultSelector() as selector:
                        selector.register(child.stdout, selectors.EVENT_READ)
                        if not selector.select(30): raise TimeoutError("Native host did not reply")
                        result=json.loads(child.stdout.readline())
                    if crash:
                        assert child.poll() is None and result["job_id"]==job
                        child.kill()
                        assert child.wait(timeout=8)==-signal.SIGKILL
                    elif child.wait(timeout=8)!=0: raise RuntimeError("Native client exit failed")
                    return result
                finally:
                    if child.poll() is None: child.kill();child.wait(timeout=8)
        with relay(api,tls,calls):
            assert query(credential)["error"]=="JOB_BOOKMARK_MISSING"
            assert query(credential,"../x")["error"]=="JOB_ID_INVALID"
            assert query("oa1."+credential[4:],job)["error"]=="ACCOUNT_KEY_INVALID"
            before=query(credential,job,True)
            assert before["execution"]=="queued" and before["version"]=="1"
            file=host/"personal-jobs.sqlite"
            assert file.is_file() and file.stat().st_mode&0o077==0
            assert credential.encode() not in file.read_bytes()
            with contextlib.closing(sqlite3.connect(file.as_uri()+"?mode=ro",uri=True)) as db:
                stored,=db.execute("SELECT bookmark FROM personal_job_bookmarks").fetchone()
                snapshot=json.loads(stored)
                assert snapshot["job_id"]==job and snapshot["last"]["version"]=="1"
                assert not set(snapshot)&{"credential","cookie","charge","reserved","execution_state","input"}
            assert query(other)["error"]=="JOB_BOOKMARK_MISSING"
            assert query(other,job)["error"]=="JOB_NOT_FOUND"
            sql(f"UPDATE jobs SET execution_state='running' WHERE job_id='{job}'")
            resumed=query(credential)
            assert resumed["job_id"]==job and resumed["version"]=="2" and resumed["execution"]=="running"
            assert query(credential)==resumed
            print("PASS native abrupt exit, private SQLite, authenticated latest revision, no cross-owner bookmark",flush=True)
            env.update(ORANGE_JOB_FIXTURE=str(tmp),ORANGE_JOB_BRIDGE=str(library))
            keyfile=tmp/"input.json"
            keyfile.touch(mode=0o600)
            keyfile.write_text(json.dumps(dict(credential=credential,job=job)))
            command=[tools["flutter"],"--suppress-analytics","test","--no-pub","--reporter","expanded","acceptance/personal_job_test.dart"]
            with tempfile.TemporaryFile() as stream:
                child=subprocess.Popen(command,env=env,cwd=APP,stdout=stream,stderr=subprocess.STDOUT)
                revoked=False
                try:
                    end=time.monotonic()+600
                    while child.poll() is None:
                        if not revoked and (tmp/"visible").exists():
                            revoke()
                            revoked=True
                            (tmp/"withdrawn").touch()
                        if time.monotonic()>end:raise TimeoutError("Flutter job recovery")
                        time.sleep(.1)
                    stream.seek(0)
                    report=stream.read().decode(errors="replace").replace(credential,"[redacted]").replace(other,"[redacted]")
                    print(report,flush=True)
                    if child.returncode or not revoked or "All tests passed!" not in report:
                        raise AssertionError("Missing Flutter job recovery evidence")
                finally:
                    if child.poll() is None:child.terminate();child.wait(timeout=10)
            assert query(credential)["error"]=="ACCOUNT_KEY_INACTIVE"
            assert any(path==READ and code==401 for path,code in calls)
            print(json.dumps(dict(native_forced_exit=True,observed_revision=resumed["version"],requests=len(calls),
                     other_owner_hidden=True,flutter_revocation_cleared=True,private_bookmark_deleted=True)),flush=True)
