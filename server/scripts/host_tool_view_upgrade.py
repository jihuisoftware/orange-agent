"""Capture a real old writer's catalogue with an explicitly simulated local response transport."""
from contextlib import closing
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import secrets
import socketserver
import sqlite3
import tempfile
import threading

def exercise(old,new,state,cfg,run,query,db,schema_after,*,attribution=False):
    def host(binary,cmd,deny=None,config=None):
        p=run(binary,"host-request",input_data={"schema_version":1,"command":cmd},cfg_in=config)
        answer=json.loads(p.stdout)["result"]
        if deny:assert p.returncode and answer=={"type":"error","code":deny},(cmd,answer)
        else:p.check_returncode()
        return answer
    def facts(path):
        return query(path,"PRAGMA user_version"),query(path,"SELECT epoch FROM runtime_host"),query(path,"SELECT count(*) FROM events")
    thread="thread:older-catalogue";ref=dict(thread_id=thread,run_id=cfg["run"]["run_id"])
    key=secrets.token_hex(32);file=state/"tool-view-fixture.key";file.touch(mode=0o600);file.write_text(key)
    first_model=[]
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*args):pass
        def do_POST(self):
            assert self.headers["Authorization"]=="Bearer "+key
            body=json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path.endswith("/input_tokens"):data=b'{"input_tokens":15}';mime="application/json"
            else:
                assert body["stream"] and self.path=="/v1/chat/completions"
                first_model.append([i["function"]["name"] for i in body["tools"]])
                message=dict(id="old-resolution",choices=[dict(index=0,delta=dict(role="assistant",content="fixture result"),finish_reason="stop")])
                data=("data: "+json.dumps(message)+"\n\ndata: [DONE]\n\n").encode();mime="text/event-stream"
            self.send_response(200);self.send_header("Content-Type",mime);self.send_header("Content-Length",str(len(data)));self.end_headers();self.wfile.write(data)
    with tempfile.TemporaryDirectory(prefix="old-tool-",dir="/private/tmp" if os.uname().sysname=="Darwin" else None) as raw:
        sock=Path(raw)/"engine.sock";original=dict(cfg)
        cfg.update(model_socket=str(sock),model_key_file=str(file))
        with socketserver.UnixStreamServer(str(sock),Handler) as backend:
            os.chmod(sock,0o600);thread_server=threading.Thread(target=backend.serve_forever,daemon=True);thread_server.start()
            try:
                host(old,dict(type="create_thread",thread_id=thread))
                host(old,dict(type="start_run",target=ref,instruction="Return a short fixture result"))
                completion=run(old,"step");completion.check_returncode();assert json.loads(completion.stdout)["phase"]=="completed"
            finally:backend.shutdown();thread_server.join(timeout=5)
        # Keep the same private roots and socket location until both readers finish.
        inv,=query(db,"SELECT invocation FROM runtime_invocations WHERE run_id=?",(ref["run_id"],))[0]
        if attribution:
            before=facts(db);assert before[0]==[(47,)] and len(first_model)==1
            trace=dict(type="invocation_attribution",target=ref,invocation_id=inv)
            host(new,trace,"unsupported_version")
            assert facts(db)==before
            damaged=state/"damaged-attribution.sqlite";damaged.touch(mode=0o600)
            with closing(sqlite3.connect(db)) as previous,closing(sqlite3.connect(damaged)) as dest,dest:
                previous.backup(dest);dest.execute("CREATE TABLE agent_derived_runs(original INTEGER)");dest.execute("INSERT INTO agent_derived_runs VALUES(47)")
            create=dict(type="create_thread",thread_id="thread:new-attribution")
            saved=facts(damaged);host(new,create,"storage_unavailable",{**cfg,"journal":str(damaged)})
            assert facts(damaged)==saved and query(damaged,"SELECT original FROM agent_derived_runs")==[(47,)]
            assert query(damaged,"SELECT count(*) FROM sqlite_schema WHERE name='agent_invocation_baseline'")==[(0,)]
            host(new,create)
            current=facts(db);assert current[0]==[(schema_after,)]
            host(new,trace,"unsupported_version")
            assert host(new,dict(type="status",target=ref))["phase"]=="completed"
            host(old,dict(type="status",target=ref),"unsupported_version")
            assert facts(db)==current and query(db,"SELECT count(*) FROM agent_invocation_attributions")==[(0,)]
            assert query(db,"SELECT state FROM runtime_invocations WHERE invocation=?",(inv,))==[("committed",)]
            return dict(schema_before=47,schema_after=schema_after,old_writer_model_fixture_calls=1,synthetic_transport=True,
                        historical_attributions=0,original_response_retained=True,prior_reader_refused=True,rollback=True,closed_epoch_preserved=True)
        captured=dict(type="invocation_tool_view",target=ref,invocation_id=inv)
        before=facts(db);assert before[0]==[(43,)] and len(first_model)==1 and len(first_model[0])==4
        old_view=host(new,captured)["view"];assert old_view["selection_revision"] is None and len(old_view["tools"])==4
        host(old,captured,"invalid_request");host(new,dict(type="read_tool_view",target=ref),"unsupported_version");assert facts(db)==before
        second={"thread_id":thread,"run_id":"next-view"};cfg["run"]["run_id"]=second["run_id"]
        host(old,dict(type="start_run",target=second,instruction="No generation requested"))
        select=dict(type="select_tool_view",target=second,change_id="first-view",expected_revision="0",tools=["search_text"])
        damaged=state/"interrupted-tools.sqlite";damaged.touch(mode=0o600)
        with closing(sqlite3.connect(db)) as source,closing(sqlite3.connect(damaged)) as dest,dest:
            source.backup(dest);dest.execute("CREATE TABLE agent_tool_view_changes(previous INTEGER)");dest.execute("INSERT INTO agent_tool_view_changes VALUES(23)")
        old_facts=facts(damaged);host(new,select,"storage_unavailable",{**cfg,"journal":str(damaged)})
        assert facts(damaged)==old_facts and query(damaged,"SELECT previous FROM agent_tool_view_changes")==[(23,)]
        expected=host(new,select)["view"]
        assert expected["revision"]=="1" and expected["tools"]==["search_text"] and host(new,select)["view"]==expected
        current=facts(db);assert current[0]==[(schema_after,)]
        assert host(new,captured)["view"]==old_view and host(new,dict(type="read_tool_view",target=second))["view"]==expected
        host(new,{**select,"change_id":"other","tools":[]},"conflict");assert facts(db)==current
        host(old,dict(type="status",target=second),"unsupported_version")
        assert query(db,"SELECT count(*) FROM agent_tool_view_snapshots")==[(0,)]
        cfg.update(original)
        return dict(schema_before=43,schema_after=schema_after,old_writer_model_fixture_calls=1,old_catalogue_tools=4,historical_selection_revision=None,
                    retained_document_sha256=old_view["document_sha256"],new_revisions=1,old_reader_refused=True,rollback=True,readonly_epoch_preserved=True,new_model_calls=0)
