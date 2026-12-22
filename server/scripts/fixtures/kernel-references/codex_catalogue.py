"""Runs only inside the network-isolated reference container. No model or credentials are loaded."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import subprocess
import threading
import time

def main():
    directory=Path("/tmp/orange-workspace")
    directory.mkdir(mode=0o700)
    (directory/"proof.txt").write_text("explicitly selected reference fixture")
    def workspace_files():
        return {p.relative_to(directory).as_posix():p.read_bytes() for p in directory.rglob("*") if p.is_file()}
    initial_workspace=workspace_files()
    observed=[]
    live=os.environ.get("ORANGE_REFERENCE_PROFILE")=="live-orange"
    transfer={}
    def receive(kind):
        msg=json.loads(input())
        if msg.get("type")!=kind:raise ValueError("Unexpected channel message while waiting for "+kind)
        return msg
    def upstream(kind,**data):
        print(json.dumps(dict(type=kind,**data)),flush=True)

    class Gateway(BaseHTTPRequestHandler):
        def log_message(self,*args):
            pass
        def reply(self,status,body):
            data=json.dumps(body).encode()
            self.send_response(status);self.send_header("Content-Type","application/json");self.send_header("Content-Length",str(len(data)));self.end_headers();self.wfile.write(data)
        def do_GET(self):
            self.reply(200,{"data":[{"id":"orange-local-fixture","object":"model"}]})
        def do_POST(self):
            size=int(self.headers.get("Content-Length","0"))
            if not 0<size<=2*1024*1024:
                return self.reply(413,{"error":{"message":"bounded request required"}})
            body=json.loads(self.rfile.read(size))
            if self.path.rstrip("/")!="/v1/responses":
                return self.reply(404,{"error":{"message":"unknown provider route"}})
            names=[]
            for item in body.get("tools",[]):
                name=item.get("name") or item.get("type")
                names.append(name)
                for member in item.get("tools",[]):
                    names.append(str(name)+"."+str(member.get("name")))
            observed.append(dict(model=body.get("model"),tools=names,stream=body.get("stream"),stored=body.get("store")))
            if live:
                if set(names)!={"request_user_input","orange_read_file"} or body.get("model")!="orange-local-fixture" or not body.get("stream"):
                    raise ValueError("Unexpected real sidecar input profile")
                ordinal=len(observed)
                if ordinal==1:
                    upstream("provider_request",ordinal=1,catalogue=names)
                    call=receive("tool_proposal")
                    assert call["arguments"]=={"path":"proof.txt"} and call["call"]
                    transfer["call"]=call["call"]
                    item={"type":"function_call","call_id":call["call"],"name":"orange_read_file","arguments":json.dumps(call["arguments"])}
                elif ordinal==2:
                    result,=[i for i in body["input"] if i.get("type")=="function_call_output" and i.get("call_id")==transfer["call"]]
                    content=result["output"]
                    texts=[content] if isinstance(content,str) else [i["text"] for i in content if isinstance(i,dict) and "text" in i]
                    if transfer["result"] not in texts:raise ValueError("Sidecar submitted a different original result")
                    upstream("provider_request",ordinal=2,result_id_matched=True,result_text_matched=True)
                    final=receive("committed_final");transfer["final"]=final["text"]
                    item={"id":"orange-final","type":"message","role":"assistant","content":[{"type":"output_text","text":final["text"]}]}
                else:
                    return self.reply(403,{"error":{"message":"Orange two-invocation budget exhausted"}})
                rid="orange-response-"+str(ordinal)
                events=[{"type":"response.created","response":{"id":rid}},{"type":"response.output_item.done","item":item},
                        {"type":"response.completed","response":{"id":rid}}]
                payload=b"".join(("event: "+e["type"]+"\ndata: "+json.dumps(e)+"\n\n").encode() for e in events)
                self.send_response(200);self.send_header("Content-Type","text/event-stream");self.send_header("Content-Length",str(len(payload)));self.end_headers();self.wfile.write(payload)
                return
            # This negative gate must run with zero model or tool effects for every catalog.
            self.reply(403,{"error":{"message":"Owner denied the model invocation","type":"permission_error","code":"orange_budget_denied"}})
    gateway=ThreadingHTTPServer(("127.0.0.1",0),Gateway)
    threading.Thread(target=gateway.serve_forever,daemon=True).start()
    port=gateway.server_port
    executable="/opt/reference/dist/bin/codex"
    version=subprocess.check_output([executable,"--version"],text=True,timeout=10).strip()
    assert version=="codex-cli 0.173.0",version
    cfg=['model="orange-local-fixture"','model_provider="orange_qa"','model_providers.orange_qa.name="Orange local QA"',
         'model_providers.orange_qa.base_url="http://127.0.0.1:'+str(port)+'/v1"','model_providers.orange_qa.wire_api="responses"',
         'model_providers.orange_qa.requires_openai_auth=false','model_providers.orange_qa.supports_websockets=false',
         'model_providers.orange_qa.request_max_retries=0','model_providers.orange_qa.stream_max_retries=0',
         'approval_policy="on-request"','sandbox_mode="read-only"','features.shell_tool=false','web_search="disabled"']
    if os.environ.get("ORANGE_REFERENCE_PROFILE")=="single-tool" or live:
        for name in ("multi_agent","goals","view_image","default_mode_request_user_input"):
            cfg.append("features."+name+"=false")
    cmd=[executable]
    for setting in cfg:cmd.extend(["-c",setting])
    cmd.extend(["app-server","--listen","stdio://"])
    with (directory.parent/"codex-stderr").open("w+") as stderr,subprocess.Popen(cmd,cwd=directory,stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                                                                               stderr=stderr,text=True,bufsize=1) as child:
        incoming=queue.Queue()
        def read_stdout():
            for line in child.stdout:
                incoming.put(json.loads(line))
            incoming.put(None)
        threading.Thread(target=read_stdout,daemon=True).start()
        methods=[]
        def send(msg):
            child.stdin.write(json.dumps(msg)+"\n");child.stdin.flush()
        def until(predicate,seconds):
            deadline=time.monotonic()+seconds
            while time.monotonic()<deadline:
                try:message=incoming.get(timeout=max(.01,deadline-time.monotonic()))
                except queue.Empty:break
                if message is None:raise RuntimeError(f"Reference exited before receipt; status {child.poll()}")
                if "method" in message:
                    methods.append(message["method"])
                    if message["method"]=="item/completed":
                        item=message["params"].get("item",{})
                        if item.get("type")=="agentMessage":
                            transfer["sidecar_text"]=item.get("text")
                    if "id" in message and live and message["method"]=="item/tool/call":
                        args=message["params"]
                        if args["threadId"]!=thread or args["turnId"]!=turn or args["callId"]!=transfer.get("call") or args["tool"]!="orange_read_file" or args["arguments"]!={"path":"proof.txt"}:
                            raise ValueError("Sidecar dynamic call differs from the authorized pending intent")
                        print(json.dumps(dict(type="sidecar_proposal",call=args["callId"],arguments=args["arguments"],name=args["tool"])),flush=True)
                        settled=receive("committed_tool_result")
                        assert settled["call"]==args["callId"] and "result" not in transfer
                        transfer["result"]=settled["text"]
                        send({"id":message["id"],"result":{"success":True,"contentItems":[{"type":"inputText","text":settled["text"]}]}})
                    elif "id" in message:
                        send({"id":message["id"],"error":{"code":-32001,"message":"No privileged actions in the comparison"}})
                if predicate(message):return message
            raise TimeoutError("Missing reference receipt after methods "+repr(methods[-12:]))
        def call(id,method,params):
            send(dict(id=id,method=method,params=params))
            m=until(lambda msg:msg.get("id")==id and "method" not in msg,40)
            if "error" in m:raise ValueError((method,m["error"]))
            return m["result"]
        try:
            hello=call(1,"initialize",{"clientInfo":{"name":"orange_reference","title":"Orange reference","version":"1.0.0"},"capabilities":{"experimentalApi":True}})
            send({"method":"initialized"})
            schema={"type":"object","properties":{"path":{"type":"string"}},"required":["path"],"additionalProperties":False}
            start=call(2,"thread/start",dict(model="orange-local-fixture",modelProvider="orange_qa",cwd=str(directory),sandbox="read-only",approvalPolicy="on-request",ephemeral=True,
                                            dynamicTools=[dict(type="function",name="orange_read_file",description="Request a user-reviewed file read",inputSchema=schema)]))
            thread=start["thread"]["id"]
            turn=call(3,"turn/start",dict(threadId=thread,input=[{"type":"text","text":"Request an approved read of proof.txt.","text_elements":[]}]))["turn"]["id"]
            done=until(lambda m:m.get("method")=="turn/completed" and m["params"]["threadId"]==thread and m["params"]["turn"]["id"]==turn,240 if live else 60)
            if live:
                assert done["params"]["turn"]["status"]=="completed" and len(observed)==2 and transfer["sidecar_text"]==transfer["final"]
                assert methods.count("item/tool/call")==1
                assert workspace_files()==initial_workspace
                upstream("sidecar_completed",provider_requests=2,reviewed_tool_calls=1,final_text_matched=True,catalogue=observed[0]["tools"],
                         reference_workspace_unchanged=True,orange_workspace_mounted=False)
                return
            assert done["params"]["turn"]["status"]=="failed" and len(observed)==1 and observed[0]["model"]=="orange-local-fixture"
            tools=observed[0]["tools"]
            assert "orange_read_file" in tools
            assert not any(m in {"item/tool/call","item/commandExecution/requestApproval","item/fileChange/requestApproval"} for m in methods)
            assert (directory/"proof.txt").read_text()=="explicitly selected reference fixture"
            print(json.dumps(dict(version=version,user_agent=hello.get("userAgent"),catalogue=tools,extra_tools=sorted(set(tools)-{"orange_read_file"}),
                                  provider_requests=1,model_invocations=0,executed_tools=0,denied_before_model=True,turn_status="failed",
                                  typed_thread_turn_matched=True)),flush=True)
        finally:
            gateway.shutdown();gateway.server_close()
            child.terminate()
            try:child.wait(timeout=3)
            except subprocess.TimeoutExpired:child.kill();child.wait()
if __name__=="__main__":main()
