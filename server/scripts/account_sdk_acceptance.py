"""Cross-language boundary fixtures and the subprocess entry point used by the real User API test."""
from contextlib import contextmanager
import json
import http.client
from urllib.parse import urlsplit
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import subprocess
import sys
import threading

ROOT=Path(__file__).resolve().parents[1]
TOKEN="oa1.01234567-89ab-4cde-8012-3456789abcde."+"f"*64
INCOME_TOKEN=TOKEN.replace("oa1.","oe1.",1)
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
        self.server.requests.append((self.path,self.headers.get("Authorization")==("Bearer "+(INCOME_TOKEN if self.path.split("?")[0]==PREFIX+"earnings" else TOKEN)),self.headers.get("Cookie") is None))
        self.server.versions.append(self.headers.get_all("Orange-Account-Version",[]))
        status,kind,body,location=self.server.reply
        self.send_response(status)
        self.send_header("Content-Type",kind)
        self.send_header("Content-Length",str(len(body)))
        if location:self.send_header("Location",location)
        for v in self.server.acknowledge:self.send_header("Orange-Account-Version",v)
        self.end_headers()
        try:self.wfile.write(body)
        except (ConnectionResetError,BrokenPipeError):pass
    def log_message(self,*args):pass

@contextmanager
def peer():
    server=ThreadingHTTPServer(("127.0.0.1",0),Handler);server.requests=[];server.versions=[];server.acknowledge=[]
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
            result=clients.call(dict(origin=origin,token=INCOME_TOKEN if op=="earnings" else TOKEN,op=op,**kwargs));assert result==expected,name;completed.append(name)
        exercise("exact_balances",wallet,{"value":wallet})
        exercise("strict_requires_ack",wallet,{"error":"response"},strict=True)
        for values,name in [(["1"],"version_one"),(["2"],"unknown_version"),(["1","1"],"duplicate_version"),(["1, 2"],"ambiguous_version")]:
            server.acknowledge=values
            for policy in (True,False):
                exercise(name+("_strict" if policy else "_compatible"),wallet,{"value":wallet} if values==["1"] else {"error":"response"},strict=policy)
        server.acknowledge=[]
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
        for token,op in ((TOKEN,"earnings"),(INCOME_TOKEN,"wallet"),(INCOME_TOKEN,"budgets"),(INCOME_TOKEN,"closure")):
            assert clients.call(dict(origin=origin,token=token,op=op,root="b:1"))=={"error":"input"}
        assert len(server.requests)==count
        entry=dict(job_id="job:1",units="9007199254740993",eligible_unix="1800000000",state="pending")
        income=dict(user_id=wallet["user_id"],owner_id=owner,data=[entry],next_cursor="job:1")
        for state in ("pending","review","available"):
            sample={**income,"data":[{**entry,"state":state}]}
            exercise("income_"+state,sample,{"value":sample},"earnings",limit=1)
        for label,field,bad in [("income_state","state","future"),("income_money","units",9007199254740993),
                               ("income_overflow","units","9223372036854775808"),("income_time","eligible_unix","01"),
                               ("income_time_overflow","eligible_unix","9223372036854775808")]:
            exercise(label,{**income,"data":[{**entry,field:bad}]},{"error":"response"},"earnings",limit=1)
        exercise("income_cursor_mismatch",{**income,"next_cursor":"job:2"},{"error":"response"},"earnings",limit=1)
        exercise("income_duplicate",{**income,"data":[entry,entry]},{"error":"response"},"earnings",limit=2)
        exercise("income_cursor_repeated",income,{"error":"response"},"earnings",after="job:1",limit=1)
        error_body={"code":"KEY_REVOKED","request_id":"r1","retry_class":"none","message":"fixture"}
        server.reply=(401,"application/json",payload(error_body),None)
        assert clients.call(dict(origin=origin,token=TOKEN,op="wallet"))=={"error":"api","status":401,"code":"KEY_REVOKED"}
        trap.reply=(200,"application/json",payload(wallet),None)
        for location in [destination+"/foreign",origin+"/other"]:
            server.reply=(307,"application/json",b"{}",location)
            assert clients.call(dict(origin=origin,token=TOKEN,op="wallet"))=={"error":"api","status":307,"code":"REDIRECT_REFUSED"}
        assert not trap.requests and all(p.startswith(PREFIX) and bearer and cookieless for p,bearer,cookieless in server.requests)
        assert all(version==["1"] for version in server.versions)
        return dict(legacy_read=True,strict_missing_rejected=True,duplicate_ack_rejected=True,all_outbound_versioned=True,packaged_languages=sorted(commands),wire_cases=completed,rejected_before_request=12,redirects_refused=2,foreign_requests=0)

def live(commands,payload,*,legacy_server=False):
    clients=Clients(commands)
    url=payload["origin"];user=payload["user"];wallet=payload["wallet"];budget=payload["budget"]
    def invoke(key,op,*,strict=not legacy_server,**args):return clients.call(dict(origin=url,token=key,op=op,strict=strict,**args))
    origin=urlsplit(url)
    assert origin.scheme=="http" and origin.hostname=="127.0.0.1"
    def version_probe(key, versions):
        conn=http.client.HTTPConnection(origin.hostname,origin.port,timeout=10)
        try:
            conn.putrequest("GET",PREFIX+"wallet");conn.putheader("Authorization","Bearer "+key)
            for v in versions:conn.putheader("Orange-Account-Version",v)
            conn.endheaders();r=conn.getresponse();return r.status,r.headers.get_all("Orange-Account-Version",[]),json.loads(r.read(1048576))
        finally:conn.close()
    if payload["revoked"]:
        for key,op in [(wallet,"wallet"),(budget,"budgets")]:
            res=invoke(key,op);assert res["error"]=="api" and res["status"]==401
        assert version_probe(wallet,["2"])[0]==401
        if legacy_server:
            assert invoke(wallet,"wallet",strict=True)["status"]==401
        return dict(revoked=True,languages=sorted(commands),legacy_server=legacy_server)
    status,versions,old=version_probe(wallet,[])
    assert status==200 and old["user_id"]==user
    if legacy_server:
        assert versions==[]
        assert invoke(wallet,"wallet",strict=True)=={"error":"response"}
        assert invoke(budget,"budgets",strict=True)=={"error":"response"}
    else:
        assert versions==["1"]
        for vs in (["2"],["1","1"],["1, 2"]):
            status,versions,denied=version_probe(wallet,vs)
            assert status==406 and not versions and denied["code"]=="UNSUPPORTED_ACCOUNT_VERSION" and "gift" not in denied
    assert version_probe(budget,["2"])[0]==403
    view=invoke(wallet,"wallet")["value"];assert view["user_id"]==view["owner_id"]==user and view["gift"]=="9007199254740993"
    scopes=set();after=None;roots=set()
    for page_number in range(2):
        opts={"limit":1}
        if after is not None:opts["after"]=after
        page=invoke(budget,"budgets",**opts)["value"];row,=page["data"]
        assert page["owner_id"]==page["user_id"]==user and row["limit"]=="13"
        scopes.add(row["scope_id"]);roots.add(row["root_budget_id"]);after=page["next_cursor"]
        assert (after is not None)==(page_number==0)
        if legacy_server:assert invoke(budget,"closure",root=row["root_budget_id"],strict=True)=={"error":"response"}
        closure=invoke(budget,"closure",root=row["root_budget_id"])["value"]
        assert closure["user_id"]==user and closure["budget"]["owner_id"]==user and closure["budget"]["state"]=="active" and closure["budget"]["open_jobs"]=="0"
    assert len(roots)==2 and scopes=={"sdk-first","sdk-second"}
    for wrong,op in [(wallet,"budgets"),(budget,"wallet")]:
        res=invoke(wrong,op);assert res["error"]=="api" and res["status"]==403
    return dict(legacy_server=legacy_server,strict_legacy_successes_refused=legacy_server,negotiated_v1=not legacy_server,old_requests_supported=True,unknown_or_repeated_refused=not legacy_server,exact_money=True,personal_budget_pages=2,closed_or_active_reads=2,scope_denied=2,languages=sorted(commands))

if __name__=="__main__":
    commands=json.loads(Path(sys.argv[1]).read_bytes())
    payload=json.load(sys.stdin)
    report=live(commands["current"],payload)
    if "previous" in commands:
        prior=live(commands["previous"],payload)
        assert prior["languages"]==report["languages"]
        report["prior_clients"]=prior["languages"]
    print(json.dumps(report))
