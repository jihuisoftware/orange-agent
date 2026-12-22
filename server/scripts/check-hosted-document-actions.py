"""Exercise a real local 0.5B model and browser against one privately registered document fixture."""
import argparse
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from threading import Thread
from urllib.parse import parse_qs,urlsplit

ROOT=Path(__file__).resolve().parents[1]
PAGE="10000000-0000-4000-8000-000000000001"
TENANT="/_edge/tenant_info"
SPACE="/wiki/api/v2/spaces/7"
SEARCH="/wiki/rest/api/search"
WIKI="/wiki/api/v2/pages/11"

def main():
    p=argparse.ArgumentParser()
    p.add_argument("--provider",choices=("notion","confluence"),required=True)
    p.add_argument("--environment",type=Path,required=True)
    p.add_argument("--node",type=Path,required=True)
    p.add_argument("--web-repo",type=Path,required=True)
    args=p.parse_args()
    private=args.environment.resolve(strict=True)
    lock=json.loads((ROOT/"config/local-model.lock.json").read_bytes())["model"]
    assert lock["sha256"]=="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db"
    cargo=shutil.which("cargo") or "/opt/homebrew/opt/rustup/bin/cargo"
    fixture="hosted-document-api-fixture"
    build=subprocess.check_output([cargo,"build","--offline","--locked","-p","orange-control-plane","--example",fixture,"--features","notion-fixture-tests,confluence-fixture-tests","--message-format=json-render-diagnostics"],cwd=ROOT,text=True)
    binary,=[r["executable"] for s in build.splitlines() if (r:=json.loads(s)).get("executable") and r["target"]["name"]==fixture]
    notion="/v1/pages/"+PAGE
    expected=[notion,notion] if args.provider=="notion" else [TENANT,SPACE,SEARCH,WIKI,SPACE,TENANT]
    hits=[];refused=[]
    class Provider(BaseHTTPRequestHandler):
        def do_GET(self):
            request=urlsplit(self.path);path=request.path
            auth=None if path==TENANT else "Bearer local-read-token"
            if (self.server!=site or path not in expected or self.headers.get("Authorization")!=auth
                    or (path==notion and self.headers.get("Notion-Version")!="2026-03-11")):
                refused.append(path);self.send_error(403);return
            hits.append(path)
            if path==notion:
                data={"object":"page","id":PAGE,"in_trash":False,"parent":{"type":"workspace","workspace":True},
                      "last_edited_time":"2026-01-01T00:00:00Z","properties":{"Name":{"type":"title","title":[{"type":"text","plain_text":"Owned document"}]}}}
            elif path==TENANT:data={"cloudId":"88888888-8888-4888-8888-888888888888"}
            elif path==SPACE:data={"id":"7","key":"OPS","status":"current"}
            elif path==SEARCH:
                q=parse_qs(request.query)
                if q.get("cql")!=['type = page AND space = "OPS" AND title ~ "Owned"'] or q.get("limit")!=["2"]:
                    refused.append(path);self.send_error(400);return
                data={"results":[{"content":{"id":"11","type":"page","space":{"key":"OPS","id":7}}}],"_links":{}}
            else:data={"id":"11","title":"Owned document","spaceId":"7","parentId":"1","status":"current","version":{"number":3}}
            body=json.dumps(data).encode();self.send_response(200)
            self.send_header("Content-Type","application/json");self.send_header("Content-Length",str(len(body)));self.end_headers();self.wfile.write(body)
        def log_message(self,*args):pass
    with ExitStack() as stack:
        temp=Path(stack.enter_context(tempfile.TemporaryDirectory()))
        site=stack.enter_context(ThreadingHTTPServer(("127.0.0.1",0),Provider))
        media=stack.enter_context(ThreadingHTTPServer(("127.0.0.1",0),Provider))
        for server in [site,media]:
            thread=Thread(target=server.serve_forever,daemon=True);thread.start()
            stack.callback(thread.join,5);stack.callback(server.shutdown)
        path=temp/"provider.json"
        path.write_text(json.dumps(dict(provider=args.provider,address=f"127.0.0.1:{site.server_port}",media=f"127.0.0.1:{media.server_port}")));path.chmod(0o600)
        env=dict(os.environ,ORANGE_MODEL_DOCUMENT_FIXTURE=str(path),ORANGE_TEST_DOCUMENT_API=binary,
                 ORANGE_CLOUD_TEST_GVISOR_ARCHIVE=str(private/"gvisor-download/gvisor-aarch64.tar.bz2"))
        subprocess.run([sys.executable,"scripts/check-cloud-model-turn.py","--web-repo",args.web_repo.resolve(),"--node",args.node.resolve(),
                        "--database-url-file",private/"database-url","--identity-config",private/"identity/user-config.json","--model-runtime-root",private/"model-runtime"],cwd=ROOT,env=env,check=True)
        assert hits==expected and not refused,(hits,refused)
    print(json.dumps(dict(provider=args.provider,model_sha256=lock["sha256"],approved_operations=1,rejected_operations=1,provider_requests=hits,external_provider=False)),flush=True)

if __name__=="__main__":main()
