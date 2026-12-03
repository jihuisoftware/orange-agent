"""Cross-language boundary fixtures and the subprocess entry point used by the real User API test."""
from contextlib import contextmanager
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
import threading

ROOT=Path(__file__).resolve().parents[1]
TOKEN="oa1.01234567-89ab-4cde-8012-3456789abcde."+"f"*64
PREFIX="/api/v1/automation/account/"

class Clients:
    def __init__(self,commands):self.commands=commands
    def call(self,request):
        results={}
        for language,command in self.commands.items():
            child=subprocess.run(command,input=json.dumps(request),capture_output=True,text=True,timeout=25)
            if child.returncode:raise AssertionError(f"{language} fixture exited {child.returncode}")
            results[language]=json.loads(child.stdout)
        first=next(iter(results.values()))
        if not all(result==first for result in results.values()):
            raise AssertionError("SDKs disagree for "+request["op"]+": "+repr(results))
        return first

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append((self.path,self.headers.get("Authorization")==("Bearer "+TOKEN),self.headers.get("Cookie") is None))
        status,kind,body,location=self.server.reply
        self.send_response(status)
        self.send_header("Content-Type",kind)
        self.send_header("Content-Length",str(len(body)))
        if location:self.send_header("Location",location)
        self.end_headers()
        try:self.wfile.write(body)
        except (ConnectionResetError,BrokenPipeError):pass
    def log_message(self,*args):pass

@contextmanager
def peer():
    server=ThreadingHTTPServer(("127.0.0.1",0),Handler);server.requests=[]
    thread=threading.Thread(target=server.serve_forever,daemon=True);thread.start()
    try:yield server,"http://127.0.0.1:"+str(server.server_port)
    finally:server.shutdown();server.server_close();thread.join(timeout=3)

def golden(commands):
    clients=Clients(commands)
    wallet=json.loads((ROOT/"sdk/fixtures/golden-wallet.json").read_bytes())
    owner=wallet["owner_id"];row=dict(root_budget_id="b:1",scope_id=owner,limit="9223372036854775807",spent="0",reserved="4",status="active")
    budget=dict(user_id=wallet["user_id"],owner_id=owner,data=[row],next_cursor="b:1")
    closure=dict(user_id=wallet["user_id"],budget=dict(owner_id=owner,root_budget_id="b:1",state="active",spent="0",reserved="4",open_jobs="1",closure_id=None,reason=None))
    def payload(obj):return json.dumps(obj,separators=(",",":")).encode()
    completed=[]
    with peer() as (server,origin),peer() as (trap,destination):
        def exercise(name,response,expected,op="wallet",**kwargs):
            server.reply=(200,"application/json",payload(response) if not isinstance(response,bytes) else response,None)
            result=clients.call(dict(origin=origin,token=TOKEN,op=op,**kwargs));assert result==expected,name;completed.append(name)
        exercise("exact_balances",wallet,{"value":wallet})
        for label,bad in [("numeric",10),("overflow","9223372036854775808"),("leading_zero","00"),("signed","-1"),("fraction","1.0")]:
            exercise(label,{**wallet,"gift":bad},{"error":"response"})
        exercise("extra_field",{**wallet,"approval":True},{"error":"response"})
        exercise("missing_amount",{k:v for k,v in wallet.items() if k!="earned"},{"error":"response"})
        exercise("duplicate_escaped_member",payload(wallet)[:-1]+b',"\\u0067ift":"0"}',{"error":"response"})
        exercise("oversize",b" "*1048577,{"error":"response"})
        exercise("wrong_utf8",b'{"gift":"\xff"}',{"error":"response"})
        exercise("budget_page",budget,{"value":budget},"budgets",limit=1,after="b:0")
        exercise("unbounded_page",{**budget,"data":[row,row]},{"error":"response"},"budgets",limit=1)
        exercise("missing_nullable",{k:v for k,v in budget.items() if k!="next_cursor"},{"error":"response"},"budgets")
        exercise("unknown_budget_state",{**budget,"data":[{**row,"status":"future_write"}]},{"error":"response"},"budgets")
        exercise("closure",closure,{"value":closure},"closure",root="b:1")
        exercise("different_root",closure,{"error":"response"},"closure",root="other")
        count=len(server.requests)
        for op,data in [("budgets",{"limit":0}),("budgets",{"after":"a/b"}),("closure",{"root":".."})]:
            assert clients.call(dict(origin=origin,token=TOKEN,op=op,**data))=={"error":"input"}
        for bad in ["http://example.invalid","https://user@example.invalid","https://example.invalid/path","https://example.invalid?x"]:
            assert clients.call(dict(origin=bad,token=TOKEN,op="wallet"))=={"error":"input"}
        assert clients.call(dict(origin=origin,token="invalid",op="wallet"))=={"error":"input"}
        assert len(server.requests)==count
        error_body={"code":"KEY_REVOKED","request_id":"r1","retry_class":"none","message":"fixture"}
        server.reply=(401,"application/json",payload(error_body),None)
        assert clients.call(dict(origin=origin,token=TOKEN,op="wallet"))=={"error":"api","status":401,"code":"KEY_REVOKED"}
        trap.reply=(200,"application/json",payload(wallet),None)
        for location in [destination+"/foreign",origin+"/other"]:
            server.reply=(307,"application/json",b"{}",location)
            assert clients.call(dict(origin=origin,token=TOKEN,op="wallet"))=={"error":"api","status":307,"code":"REDIRECT_REFUSED"}
        assert not trap.requests and all(p.startswith(PREFIX) and bearer and cookieless for p,bearer,cookieless in server.requests)
        return dict(packaged_languages=sorted(commands),wire_cases=completed,rejected_before_request=8,redirects_refused=2,foreign_requests=0)

def live(commands,payload):
    clients=Clients(commands)
    url=payload["origin"];user=payload["user"];wallet=payload["wallet"];budget=payload["budget"]
    def invoke(key,op,**args):return clients.call(dict(origin=url,token=key,op=op,**args))
    if payload["revoked"]:
        for key,op in [(wallet,"wallet"),(budget,"budgets")]:
            res=invoke(key,op);assert res["error"]=="api" and res["status"]==401
        return dict(revoked=True,languages=sorted(commands))
    view=invoke(wallet,"wallet")["value"];assert view["user_id"]==view["owner_id"]==user and view["gift"]=="9007199254740993"
    scopes=set();after=None;roots=set()
    for page_number in range(2):
        opts={"limit":1}
        if after is not None:opts["after"]=after
        page=invoke(budget,"budgets",**opts)["value"];row,=page["data"]
        assert page["owner_id"]==page["user_id"]==user and row["limit"]=="13"
        scopes.add(row["scope_id"]);roots.add(row["root_budget_id"]);after=page["next_cursor"]
        assert (after is not None)==(page_number==0)
        closure=invoke(budget,"closure",root=row["root_budget_id"])["value"]
        assert closure["user_id"]==user and closure["budget"]["owner_id"]==user and closure["budget"]["state"]=="active" and closure["budget"]["open_jobs"]=="0"
    assert len(roots)==2 and scopes=={"sdk-first","sdk-second"}
    for wrong,op in [(wallet,"budgets"),(budget,"wallet")]:
        res=invoke(wrong,op);assert res["error"]=="api" and res["status"]==403
    return dict(exact_money=True,personal_budget_pages=2,closed_or_active_reads=2,scope_denied=2,languages=sorted(commands))

if __name__=="__main__":
    commands=json.loads(Path(sys.argv[1]).read_bytes())
    print(json.dumps(live(commands,json.load(sys.stdin))))
