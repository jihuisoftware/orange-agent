"""Verify a real v48 adapter's preserved response to the same HTTP 429 handled by v49."""
import json
import os
from pathlib import Path
import secrets
import socketserver
import sqlite3
import tempfile
import threading
from contextlib import closing
from http.server import BaseHTTPRequestHandler


def exercise(old,new,state,cfg,run,query,db,schema_after):
    key=state/"rate.key";key.touch(mode=0o600);key.write_text(secrets.token_hex(32))
    requests=[]
    class Refusal(BaseHTTPRequestHandler):
        def log_message(self,*args):pass
        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            assert self.headers['Authorization']=='Bearer '+key.read_text()
            requests.append(self.path)
            self.send_response(429);self.send_header("Content-Length","0");self.end_headers()
    with tempfile.TemporaryDirectory(prefix="oa-rate-",dir="/private/tmp" if os.uname().sysname=="Darwin" else None) as private:
        socket=Path(private)/"engine.sock"
        cfg.update(model_socket=str(socket),model_key_file=str(key))
        def call(exe,cmd):
            r=run(exe,cmd);r.check_returncode();return json.loads(r.stdout)
        with socketserver.UnixStreamServer(str(socket),Refusal) as server:
            os.chmod(socket,0o600);thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
            try:
                assert call(old,"start")["phase"]=="ready" and call(old,"step")["phase"]=="recovery_required"
                before=call(old,"model-observation");assert before["adapter_code"]=="unavailable" and query(db,"PRAGMA user_version")==[(48,)]
                damaged=state/"broken-rate.sqlite";damaged.touch(mode=0o600)
                with closing(sqlite3.connect(db)) as source,closing(sqlite3.connect(damaged)) as dest,dest:
                    source.backup(dest);dest.execute("CREATE TABLE runtime_model_observations_v48(saved INTEGER)")
                epoch=query(damaged,"SELECT epoch FROM runtime_host")
                result=run(new,"show",cfg_in={**cfg,"journal":str(damaged)})
                assert result.returncode and query(damaged,"PRAGMA user_version")==[(48,)] and query(damaged,"SELECT epoch FROM runtime_host")==epoch
                assert call(new,"model-observation")==before and query(db,"PRAGMA user_version")==[(schema_after,)]
                assert call(new,"step")["phase"]=="recovery_required" and len(requests)==1
                assert "UnsupportedVersion" in run(old,"show").stderr
                # An independent journal avoids reusing a quarantined workspace after an unknown dispatch.
                next_db=state/"current.sqlite";cfg.update(journal=str(next_db),grant_id='new-private-grant')
                cfg["run"].update(run_id="post-upgrade",environment=call(new,"grant-info")["environment"])
                assert call(new,"start")["phase"]=="ready" and call(new,"step")["phase"]=="recovery_required"
                after=call(new,"model-observation");assert after["adapter_code"]=="rate_limited" and len(requests)==2
                assert call(new,"step")["phase"]=="recovery_required" and len(requests)==2
            finally:server.shutdown();thread.join(timeout=5)
    return dict(schema_before=48,schema_after=schema_after,prior_typed_code=before["adapter_code"],current_typed_code=after["adapter_code"],
                preserved_original=True,rollback=True,rate_responses=2,generation_requests=0,tool_effects=0)
