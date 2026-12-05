"""Open genuine approved v1 quotation reads with the successor binary after process exit."""
from http.server import BaseHTTPRequestHandler
import json
import os
from pathlib import Path
import secrets
import socketserver
import tempfile
import threading
import time


def exercise(old, new, state, cfg, run, query, db, schema_after):
    path = "proof.txt"
    (Path(cfg["workspace"]) / path).write_text("preserved quotation\n")
    secret = secrets.token_hex(32)
    key = state / "model.key"
    key.touch(mode=0o600)
    key.write_text(secret)
    schemas = []

    class Model(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            assert self.headers["Authorization"] == "Bearer " + secret
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if self.path.endswith("/input_tokens"):
                body, mime = b'{"input_tokens":15}', "application/json"
            else:
                assert self.path == "/v1/chat/completions" and request["stream"]
                tool, = request["tools"]
                assert tool["function"]["name"] == "read_file"
                schemas.append(tool["function"]["parameters"])
                call = dict(index=0, id="read-1", type="function",
                            function=dict(name="read_file", arguments=json.dumps({"path":path})))
                delta = dict(role="assistant", tool_calls=[call])
                event = dict(id="quote-read", choices=[dict(index=0, delta=delta, finish_reason="tool_calls")])
                body = ("data: " + json.dumps(event) + "\n\ndata: [DONE]\n\n").encode()
                mime = "text/event-stream"
            self.send_response(200)
            self.send_header("Content-Type", mime)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    def host(exe, kind, **fields):
        p = run(exe, "host-request", input_data={"schema_version":1,"command":{"type":kind, **fields}})
        p.check_returncode()
        return json.loads(p.stdout)["result"]

    def step(exe):
        result = run(exe, "step")
        result.check_returncode()
        return json.loads(result.stdout)

    pins = []
    with tempfile.TemporaryDirectory(prefix="quote-upgrade-", dir="/private/tmp" if os.uname().sysname=="Darwin" else None) as scratch:
        sock = Path(scratch) / "engine.sock"
        cfg.update(model_socket=str(sock), model_key_file=str(key))
        with socketserver.UnixStreamServer(str(sock), Model) as backend:
            os.chmod(sock, 0o600)
            thread = threading.Thread(target=backend.serve_forever, daemon=True)
            thread.start()
            try:
                for label, writer in (("historical",old), ("successor",new)):
                    cfg["run"]["run_id"] = label
                    target = dict(thread_id="thread:"+label,run_id=label)
                    host(writer,"create_thread",thread_id=target["thread_id"])
                    host(writer,"start_quoted_run",target=target,instruction="Read proof.txt.",paths=[path])
                    view = step(writer)
                    item, = view["pending"]
                    op = item["operation_id"]
                    review = host(writer,"review_tool",target=target,operation_id=op)
                    assert review["arguments"]["path"] == path
                    assert host(new,"review_tool",target=target,operation_id=op)["binding"] == review["binding"]
                    host(writer,"approve_tool",binding=review["binding"],expires_unix=str(int(time.time())+120))
                    sql = "SELECT execution_digest FROM runtime_tool_approvals WHERE operation_id=?"
                    pin, = query(db,sql,(op,))[0]
                    assert step(new)["phase"] == "ready"
                    assert query(db,sql,(op,)) == [(pin,)]
                    assert query(db,"SELECT state,context_applied FROM operations WHERE operation_id=?",(op,)) == [("succeeded",1)]
                    assert query(db,"SELECT count(*) FROM approvals WHERE operation_id=?",(op,)) == [(1,)]
                    pins.append(pin)
            finally:
                backend.shutdown()
                thread.join(timeout=5)
    assert len(schemas)==2 and "end_line" in schemas[0]["properties"]
    assert schemas[1]=={"type":"object","properties":{"path":{"type":"string","enum":[path]}},"required":["path"],"additionalProperties":False}
    assert pins[0]!=pins[1] and query(db,"PRAGMA user_version")==[(schema_after,)]
    return dict(schema_after=schema_after, model_wire="private fixture", model_calls=2,
                old_approval_reopened=True, distinct_durable_execution_pins=pins, actual_file_reads=2)
