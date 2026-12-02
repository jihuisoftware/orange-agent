#!/usr/bin/env python3.12
"""Check a generated local Apache ingress against two real static distributions and recorded HTTP peers."""
import argparse
import copy
from contextlib import ExitStack,contextmanager
import hashlib
from http.client import HTTPSConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time

from platform_test_pki import prepare

ROOT=Path(__file__).resolve().parents[1]


@contextmanager
def peer():
    seen=[]
    class Handler(BaseHTTPRequestHandler):
        def log_message(self,*args):pass
        def do_GET(self):
            seen.append((self.path,dict((k.lower(),v) for k,v in self.headers.items())))
            self.send_response(409);self.send_header("Set-Cookie","fixture=1; HttpOnly");self.end_headers();self.wfile.write(b"peer response")
    with ThreadingHTTPServer(("127.0.0.1",0),Handler) as server:
        th=threading.Thread(target=server.serve_forever,daemon=True);th.start()
        try:yield server.server_port,seen
        finally:server.shutdown();th.join(timeout=3)


def free_ports(n):
    with ExitStack() as stack:
        ports=[]
        for _ in range(n):
            s=stack.enter_context(socket.socket());s.bind(("127.0.0.1",0));ports.append(s.getsockname()[1])
        return ports


def apache_settings():
    binary=shutil.which("httpd") or shutil.which("apache2") or "/usr/sbin/httpd"
    mods=next(d for d in (Path("/usr/libexec/apache2"),Path("/usr/lib/apache2/modules")) if d.is_dir())
    built=subprocess.check_output([binary,"-l"],text=True)
    names=("mpm_event","unixd","authz_core","ssl","proxy","proxy_http","rewrite","headers","dir","mime","alias")
    modules=[]
    for name in names:
        filename="mod_"+name
        if filename+".c" in built or (name=="unixd" and "unixd.c" in built):continue
        modules.append(f'LoadModule {name}_module "{mods/(filename+".so")}"')
    return binary,modules


@contextmanager
def server(root,tool,doc):
    binary,modules=apache_settings()
    config=root/"ingress.json";config.write_text(json.dumps(doc))
    result=subprocess.run([sys.executable,"-I",tool,config],capture_output=True,text=True,check=True)
    types=root/"mime.types";types.write_text("text/html html\ntext/javascript js mjs\ntext/css css\napplication/json json\nimage/svg+xml svg\n")
    (root/"httpd.conf").write_text("\n".join([*modules,"ServerName 127.0.0.1","PidFile local.pid","ErrorLog local-error.log","DefaultRuntimeDir .","Mutex file:. default",
        "StartServers 1","ServerLimit 1","ThreadsPerChild 12","MaxRequestWorkers 12","MinSpareThreads 1","MaxSpareThreads 13",
        "LogLevel warn","TypesConfig mime.types","<Directory />","Require all denied","</Directory>",result.stdout]))
    command=[binary,"-d",str(root),"-f",str(root/"httpd.conf")]
    subprocess.run([*command,"-t"],check=True,timeout=10)
    proc=subprocess.Popen([*command,"-DFOREGROUND"],stdout=subprocess.DEVNULL,stderr=subprocess.PIPE)
    try:
        deadline=time.monotonic()+12
        while True:
            if proc.poll() is not None:
                error=root/"local-error.log"
                details=error.read_text(errors="replace")[-1800:] if error.is_file() else proc.stderr.read(2048).decode(errors="replace")
                raise RuntimeError("Local Apache failed before traffic: "+details)
            try:
                with socket.create_connection(("127.0.0.1",doc["web"]["https_port"]),timeout=.2):break
            except OSError:
                if time.monotonic()>deadline:raise
                time.sleep(.1)
        yield
    finally:
        if proc.poll() is None:proc.send_signal(signal.SIGTERM)
        try:proc.communicate(timeout=12)
        except subprocess.TimeoutExpired:proc.kill();proc.communicate(timeout=5);raise


def fetch(context,port,path,headers=None,method="GET",payload=None):
    conn=HTTPSConnection("127.0.0.1",port,context=context,timeout=6)
    try:
        conn.request(method,path,body=payload,headers=headers or {})
        r=conn.getresponse();return r.status,r.read(),{k.lower():v for k,v in r.getheaders()}
    finally:conn.close()


def exercise(tool,web,admin):
    with tempfile.TemporaryDirectory() as td,peer() as (user_api,reads),peer() as (admin_api,audits):
        root=Path(td).resolve();tls=root/"tls";tls.mkdir(mode=0o700);prepare(tls)
        ctx=ssl.create_default_context(cafile=str(tls/"host-ca.pem"))
        web_port,admin_port=free_ports(2)
        override=root/"download-$1-origin.json";override.write_text('{"version":1,"origin":"https://objects.example.invalid"}')
        doc={"version":1,"environment":"development"}
        for name,site,port,api in (("web",web,web_port,user_api),("admin",admin,admin_port,admin_api)):
            doc[name]={"release_dir":str(site),"manifest_sha256":hashlib.sha256((site/"manifest.json").read_bytes()).hexdigest(),
                       "https_port":port,"api_port":api,"certificate":str(tls/"gateway.pem"),"private_key":str(tls/"gateway.key")}
        doc["web"]["object_config"]=str(override)
        for role,changes in (("admin",{"release_dir":str(web),"manifest_sha256":doc["web"]["manifest_sha256"]}),
                             ("web",{"manifest_sha256":"0"*64}),("admin",{"api_port":web_port}),
                             ("web",{"bind":"0.0.0.0"}),("admin",{"object_config":str(override)})):
            bad=copy.deepcopy(doc);bad[role].update(changes)
            file=root/"invalid.json";file.write_text(json.dumps(bad))
            refusal=subprocess.run([sys.executable,"-I",tool,file],capture_output=True,timeout=10)
            assert refusal.returncode!=0 and not refusal.stdout
        with server(root,tool,doc):
            for name,site,port,allowed,denied,requests in (("web",web,web_port,"/api/v1/","/admin/v1/",reads),("admin",admin,admin_port,"/admin/v1/","/api/v1/",audits)):
                status,body,_=fetch(ctx,port,"/nested/deep-link");assert status==200 and body==(site/"site/index.html").read_bytes(),(name,status)
                for url in (denied+"session",allowed.replace("v1","v2")+"missing","/assets/lost.js","/artifact-download.json/other","/readyz","/metadata/contract-snapshot.json"):
                    assert fetch(ctx,port,url)[0]==404,url
                assert not requests
                assert fetch(ctx,port,"/",{"Host":"other.example.invalid"})[0]==421
                h={"Cookie":"__Host-orange-user=u; __Host-orange-admin=a; __Host-orange-admin-flow=af; __Host-orange-user-flow=uf",
                   "Authorization":"Bearer synthetic","Forwarded":"for=untrusted.invalid","X-Forwarded-For":"untrusted.invalid","Origin":f"https://127.0.0.1:{port}"}
                status,body,headers=fetch(ctx,port,allowed+"session",h)
                assert (status,body,headers.get("set-cookie"))==(409,b"peer response","fixture=1; HttpOnly")
                path,observed=requests[-1];assert path==allowed+"session" and observed["origin"]==h["Origin"]
                assert observed["cookie"]==("__Host-orange-user=u; __Host-orange-user-flow=uf" if name=="web" else "__Host-orange-admin=a; __Host-orange-admin-flow=af")
                assert "forwarded" not in observed and "untrusted.invalid" not in observed.get("x-forwarded-for","")
                assert observed.get("authorization")==("Bearer synthetic" if name=="web" else None)
            status,body,headers=fetch(ctx,web_port,"/artifact-download.json")
            assert status==200 and body==override.read_bytes() and "https://objects.example.invalid" in headers["content-security-policy"]
            assert "https://objects.example.invalid" not in fetch(ctx,admin_port,"/")[2]["content-security-policy"]
        print("PASS Apache TLS static bundles, reserved paths, separate backend credentials, original HTTP errors and approved object origin")


if __name__=="__main__":
    if not __debug__:raise SystemExit("Active assertions required")
    cli=argparse.ArgumentParser()
    cli.add_argument("--tool",type=Path,default=ROOT/"distribution/platform/render-browser-ingress.py")
    cli.add_argument("--web",required=True,type=Path);cli.add_argument("--admin",required=True,type=Path)
    cli.add_argument("--platform",type=Path,help="Also exercise installed native APIs and a Chrome WSS client")
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--web-repo",type=Path)
    args=cli.parse_args()
    if args.platform and not args.web_repo:cli.error("Chrome requires --web-repo with pinned development dependencies")
    exercise(args.tool.resolve(),args.web.resolve(),args.admin.resolve())
    if args.platform:
        from browser_ingress_authority import verify
        verify(args,server,free_ports,fetch)
