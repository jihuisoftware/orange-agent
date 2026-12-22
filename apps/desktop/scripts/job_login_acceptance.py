"""Route a single desktop fixture's job-only requests to its private API over TLS."""
import contextlib
import http.client
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from urllib.parse import urlsplit,parse_qs
import uuid

from environment import APP,ROOT,tool_environment


@contextlib.contextmanager
def serve(api,tls,observed):
    endpoint=urlsplit(api)
    if endpoint.scheme!="http" or endpoint.hostname!="127.0.0.1" or not endpoint.port:
        raise ValueError("Requires a private loopback User API")
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*args):pass
        def forward(self):
            if self.headers.get("Cookie") or not self.headers.get("Authorization","").startswith("Bearer oj1."):
                self.send_error(401)
                return
            if self.command=="GET":
                if not re.fullmatch(r"/api/v1/automation/job-recovery(/owners/[0-9a-f-]{36}/jobs/[0-9a-f-]{36})?",self.path):
                    self.send_error(404)
                    return
            elif self.path!="/api/v1/automation/job-pairing":
                self.send_error(404)
                return
            size=int(self.headers.get("Content-Length","0"))
            if not 0<=size<=512:
                self.send_error(400)
                return
            body=self.rfile.read(size) if size else None
            c=http.client.HTTPConnection(endpoint.hostname,endpoint.port,timeout=10)
            try:
                c.request(self.command,self.path,body,{"Content-Type":"application/json","Authorization":self.headers["Authorization"]})
                r=c.getresponse()
                data=r.read(16385)
                observed.append((self.command,r.status))
                self.send_response(r.status)
                for key,value in r.getheaders():
                    if key.lower() in ("content-type","x-orange-job-version","cache-control"):
                        self.send_header(key,value)
                self.send_header("Content-Length",str(len(data)))
                self.end_headers()
                self.wfile.write(data)
            finally:c.close()
        do_GET=do_POST=do_DELETE=forward
    with ThreadingHTTPServer(("127.0.0.1",43122),Handler) as server:
        ctx=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(tls/"cert.pem",tls/"key.pem")
        server.socket=ctx.wrap_socket(server.socket,server_side=True)
        thread=threading.Thread(target=server.serve_forever,daemon=True)
        thread.start()
        try:yield
        finally:server.shutdown();thread.join(timeout=5)


def qualify(api,sql,login,bridge):
    env,tools=tool_environment()
    if bridge is None:raise ValueError("Supply an explicit test framework")
    env.update(CARGO_NET_OFFLINE="true",CARGO_BUILD_JOBS="1",CARGO_INCREMENTAL="0",CARGO_PROFILE_DEV_DEBUG="0",
               CARGO_PROFILE_TEST_DEBUG="0",ORANGE_PAIR_LIBRARY=str(bridge.resolve(strict=True)))
    calls=[]
    with tempfile.TemporaryDirectory(prefix="orange-desktop-pair-") as directory:
        tmp=Path(directory).resolve()
        host=tmp/"host";host.mkdir(mode=0o700)
        tls=tmp/"tls"
        subprocess.run([sys.executable,"-B",ROOT/"scripts/prepare-personal-account-dev-tls.py","--output",tls],check=True)
        env["ORANGE_PAIR_WORK"]=str(tmp)
        command=[tools["flutter"],"--suppress-analytics","test","--no-pub","--reporter","expanded","acceptance/personal_login_test.dart"]
        with serve(api,tls,calls),tempfile.TemporaryFile() as log:
            child=subprocess.Popen(command,cwd=APP,env=env,stdout=log,stderr=subprocess.STDOUT)
            code=None
            link=tmp/"start"
            try:
                timeout=time.monotonic()+900
                while child.poll() is None:
                    if code is None and link.is_file():
                        url=link.read_text()
                        link.unlink()
                        address=urlsplit(url)
                        assert address.netloc=="127.0.0.1:43122" and address.scheme=="https"
                        assert address.path=="/api/v1/auth/desktop-job" and not address.fragment
                        assert set(parse_qs(address.query))=={"grant","verifier"} and "oj1." not in url
                        grant=str(uuid.UUID(parse_qs(address.query)["grant"][0]))
                        code=login(address.path+"?"+address.query)
                        assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
                        result=sql(f"SELECT user_id,owner_id FROM personal_job_pairings WHERE pairing_id='{grant}' AND NOT accepted")
                        user,owner=[str(uuid.UUID(item)) for item in result.split("|")]
                        job,budget,quote,invocation=[str(uuid.uuid4()) for _ in range(4)]
                        sql(f"""BEGIN;
                         INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{budget}','{owner}','pairing-local',500);
                         INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                            VALUES('{quote}','{owner}','{budget}','{invocation}','{'a'*64}','login-fixture',0,now()+interval '5 minutes');
                         INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,reserved,held_gift,held_earned,held_purchased,submitting_user_id)
                            VALUES('{job}','{owner}','{budget}','{invocation}','primary','{quote}','{'b'*64}','queued',0,0,0,0,'{user}');
                        COMMIT;""")
                        pending=tmp/"input.pending"
                        pending.touch(mode=0o600)
                        pending.write_text(json.dumps(dict(job=job,proof=code,grant=grant)))
                        pending.replace(tmp/"input.json")
                    if time.monotonic()>timeout:raise TimeoutError("Personal pairing fixture timed out")
                    time.sleep(.07)
                log.seek(0)
                report=log.read().decode(errors="replace")
                if code:report=report.replace(code,"[redacted]")
                print(re.sub(r"oj1\.[0-9a-f.-]+","[redacted]",report),flush=True)
                assert code and child.returncode==0 and "+1: All tests passed!" in report
                assert calls==[("POST",200),("GET",200),("GET",200),("DELETE",204)],calls
                assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
                assert sql("SELECT count(*) FROM jobs")=="1" and sql("SELECT count(*) FROM job_settlements")=="0"
                assert sql(f"SELECT count(*) FROM personal_job_pairings WHERE pairing_id='{grant}'")=="0"
                for record in host.glob("personal-jobs.sqlite*"):
                    assert b"oj1." not in record.read_bytes() and code.encode() not in record.read_bytes()
            finally:
                if child.poll() is None:
                    child.terminate()
                    child.wait(timeout=15)
    print("PASS Flutter login confirmation, signed-in identity, job status over TLS and explicit disconnect; no desktop login cookie",flush=True)
