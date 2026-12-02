#!/usr/bin/env python3.12
"""Validate deployment roles and their boundaries using the installed binaries and an owned development database."""
import argparse
import hashlib
import signal
import time
import copy
from contextlib import ExitStack
import json
import os
from pathlib import Path
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
from urllib.parse import unquote,urlsplit

from owned_postgres import database
from platform_package_smoke import check_running, listening, request
from platform_test_pki import prepare

ROOT=Path(__file__).resolve().parents[1]


def handshake(port,server_pki,client_pki):
    ctx=ssl.create_default_context(cafile=str(server_pki/"host-ca.pem"))
    ctx.set_alpn_protocols(["h2"]);ctx.load_cert_chain(client_pki/"host.pem",client_pki/"host.key")
    with socket.create_connection(("127.0.0.1",port),timeout=3) as raw,ctx.wrap_socket(raw,server_hostname="localhost") as channel:
        assert channel.selected_alpn_protocol()=="h2"
        assert hashlib.sha256(channel.getpeercert(binary_form=True)).digest()==hashlib.sha256((server_pki/"gateway.der").read_bytes()).digest()
        channel.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"+bytes.fromhex("000000040000000000"))
        return bool(channel.recv(9))


def check_roles(package,private):
    # The co-hosted gateway can emit both readiness lines in one write. Reading one
    # buffered line per selector event can strand the second line in userspace.
    child="import os,signal;signal.signal(signal.SIGINT,lambda *_:exit(0));os.write(2,b'Worker gateway listening on 127.0.0.1:42001\\nUser API listening on 127.0.0.1:42002\\n');signal.pause()"
    with listening(sys.executable,{"PATH":os.defpath},"User API","-c",child) as addr:
        assert addr=="http://127.0.0.1:42002"
    tool=package/"platform-role.py"
    sample=json.loads((package/"config/development-roles.example.json").read_bytes())
    with tempfile.TemporaryDirectory() as tmp,database(private/"database-url","orange_role_stack_") as (_,url):
        work=Path(tmp)
        file=work/'deploy $role %n.json'
        token="synthetic-parent-secret"
        env=dict(os.environ,ORANGE_STRIPE_TEST_CONFIG=str(work/"absent"),ORANGE_DATABASE_URL_FILE="/invalid",DATABASE_URL=token,
                 ORANGE_WORKER_GATEWAY_CONFIG="/invalid",ORANGE_ADMIN_CONFIG_FILE="/invalid")
        db=urlsplit(url);pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username),
              PGPASSWORD=unquote(db.password or ""),PGDATABASE=db.path[1:],PGCONNECT_TIMEOUT="5")
        psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        def sql(q):
            return subprocess.check_output([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],input=q,text=True,env=pg).strip()
        def call(action,doc,role=None):
            file.write_text(json.dumps(doc))
            argv=[sys.executable,"-I",tool,action,file]+([role] if role else [])
            return subprocess.run(argv,capture_output=True,env=env,text=True,timeout=15)
        with ExitStack() as sockets:
            ports=[]
            for _ in range(4):
                listener=sockets.enter_context(socket.socket())
                listener.bind(("127.0.0.1",0))
                ports.append(listener.getsockname()[1])
        (work/"db").write_text(url);(work/"db").chmod(0o600)
        (work/"objects").mkdir(mode=0o700)
        tls=work/"tls";tls.mkdir(mode=0o700);prepare(tls)
        (tls/"platform-host-ca.pem").symlink_to(tls/"host-ca.pem")
        worker_pki=work/"worker-pki";worker_pki.mkdir(mode=0o700);prepare(worker_pki)
        gw=tls/"worker.json";gw.write_text(json.dumps({"gateway_instance_id":"local-stack",
            "server_certificate_file":str(worker_pki/"gateway.pem"),"server_key_file":str(worker_pki/"gateway.key"),"client_ca_file":str(worker_pki/"host-ca.pem")}));gw.chmod(0o600)
        roles=sample["roles"]
        for idx,(role,config) in enumerate(roles.items()):
            config["bind"]=f"127.0.0.1:{ports[idx]}"
            if "database_url_file" in config:config["database_url_file"]="db"
        for role,name in (("user-api","user"),("admin-api","admin")):roles[role]["identity_file"]=str(private/"identity"/(name+"-config.json"))
        roles["worker-gateway"]["tls"]="tls/worker.json"
        roles["cloud-host-gateway"]["tls"]="tls"
        for role,bad in [("admin-api",{"bind":"0.0.0.0:43101"}),("admin-api",{"bind":roles["user-api"]["bind"]}),("admin-api",{"identity_file":roles["user-api"]["identity_file"]}),
                         ("worker-gateway",{"database_url_file":"db"}),("user-api",{"artifact_s3_config":"s3.json"}),("admin-api",{"env":{"DATABASE_URL":token}})]:
            invalid=copy.deepcopy(sample);invalid["roles"][role].update(bad)
            proc=call("describe",invalid)
            assert proc.returncode and not proc.stdout and token not in proc.stderr
        result=call("describe",sample);result.check_returncode();description=json.loads(result.stdout)
        assert description["cohosted_worker_gateway"] and description["processes"]==["admin-api","cloud-host-gateway","user-api"]
        assert call("systemd",sample,"worker-gateway").returncode!=0
        unit=call("systemd",sample,"admin-api");unit.check_returncode()
        assert "deploy $$role %%n.json" in unit.stdout and token not in unit.stdout and url not in unit.stdout
        separate=copy.deepcopy(sample)
        separate["roles"]["worker-gateway"].update(placement="standalone",database_url_file="db")
        assert "worker-gateway" in json.loads(call("describe",separate).stdout)["processes"]
        file.write_text(json.dumps(sample))
        with listening(sys.executable,env,"User API","-I",tool,"run",file,"user-api") as user, listening(sys.executable,env,"Admin API","-I",tool,"run",file,"admin-api") as admin:
            assert user.endswith(":"+str(ports[0])) and admin.endswith(":"+str(ports[1]))
            assert handshake(ports[2],worker_pki,worker_pki)
            check_running(user,admin,private/"identity/user-config.json",private/"identity/admin-config.json",
                          request,sql,len(list((package/"migrations").glob("*.sql"))))
        file.write_text(json.dumps(separate))
        children=[]
        try:
            for role in ("worker-gateway","cloud-host-gateway"):
                children.append(subprocess.Popen([sys.executable,"-I",tool,"run",file,role],env=env,stdout=subprocess.DEVNULL,stderr=subprocess.PIPE))
            for port,own,foreign in ((ports[2],worker_pki,tls),(ports[3],tls,worker_pki)):
                deadline=time.monotonic()+35
                while True:
                    assert all(p.poll() is None for p in children),"Gateway stopped before readiness"
                    try:
                        assert handshake(port,own,own)
                        break
                    except ConnectionRefusedError:
                        if time.monotonic()>deadline:raise
                        time.sleep(.1)
                try:accepted=handshake(port,own,foreign)
                except (ssl.SSLError,ConnectionResetError,BrokenPipeError):accepted=False
                assert not accepted,"A gateway accepted the other trust domain's client"
        finally:
            for child in children:
                if child.poll() is None:child.send_signal(signal.SIGINT)
            for child in children:
                try:_,diag=child.communicate(timeout=12)
                except subprocess.TimeoutExpired:
                    child.kill();child.communicate(timeout=4);raise
                assert child.returncode==0 and token.encode() not in diag
        print("PASS separate Worker and Host gateway trusts with real HTTP/2 over mutual TLS")
    print("PASS installed user and Admin role entry points, distinct sessions, co-hosted Worker mTLS and configuration refusals")


if __name__=="__main__":
    if not __debug__:raise SystemExit("Active assertions required")
    from verified_platform_archive import binaries
    cli=argparse.ArgumentParser()
    cli.add_argument("--package-root",type=Path,help="Previously verified extracted development package")
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    a=cli.parse_args()
    with binaries(a.package_root/"bin" if a.package_root else None) as programs:
        check_roles(programs.parent,a.environment.resolve(strict=True))
