#!/usr/bin/env python3.12
"""Check bounded HTTP admission using only private API children, a disposable database, and small synthetic bodies."""
import argparse
import hashlib
from http.client import HTTPConnection, RemoteDisconnected
import json
import os
from pathlib import Path
import secrets
import select
import shutil
import socket
import subprocess
import tempfile
import time
from urllib.parse import unquote,urlsplit
import uuid

from owned_postgres import database
from platform_package_smoke import listening
from verified_platform_archive import binaries

ROOT=Path(__file__).resolve().parents[1]


def connection(origin):
    u=urlsplit(origin)
    if u.scheme!="http" or u.hostname!="127.0.0.1" or not u.port:raise ValueError("owned loopback API required")
    return HTTPConnection(u.hostname,u.port,timeout=9)


def received(c):
    reply=c.getresponse()
    return reply.status,dict((k.lower(),v) for k,v in reply.getheaders()),reply.read(65537)


def call(origin,method,path,headers=None,body=None):
    client=connection(origin)
    try:
        client.request(method,path,headers=headers or {},body=body)
        return received(client)
    finally:client.close()


def partial(origin,method,path,headers,prefix,length,*,wait_for_continue=False):
    client=connection(origin)
    client.putrequest(method,path)
    for k,v in {**headers,"Content-Length":str(length)}.items():client.putheader(k,v)
    if wait_for_continue:
        # The final response must not race ahead of this slow request. HTTP 100 is
        # emitted when the admitted handler polls its body, before the body arrives.
        client.putheader("Expect","100-continue")
        client.endheaders()
        interim=b""
        while b"\r\n\r\n" not in interim:
            chunk=client.sock.recv(1024-len(interim))
            if not chunk:raise RuntimeError("No continue response for admitted body")
            interim+=chunk
            if len(interim)>=1024:raise ValueError("Unexpected interim header size")
        assert interim.split(b"\r\n",1)[0].lower()==b"http/1.1 100 continue",interim[:50]
        client.send(prefix)
    else:
        client.endheaders(prefix)
    return client


def refusal(result,status,code):
    actual,headers,body=result
    assert actual==status and headers.get("cache-control")=="no-store",(actual,status,body[:180])
    data=json.loads(body);assert data["code"]==code and data["request_id"],(data.get("code"),code)
    retry="query_original" if status==408 else "backoff"
    assert data["retry_class"]==headers.get("x-orange-retry-class")==retry
    if status!=408:assert headers.get("retry-after")=="1"


def json_call(base,method,path,h,body=None):
    status,_,raw=call(base,method,path,h,json.dumps(body) if body is not None else None)
    assert status==200,(method,path,status,raw[:128])
    return json.loads(raw)


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--environment",type=Path,default=ROOT/".local")
    cli.add_argument("--bin-directory",type=Path,help="Native build; omit to verify and extract the current package")
    args=cli.parse_args();private=args.environment.resolve(strict=True)
    user_cfg=private/"identity/user-config.json";origin=json.loads(user_cfg.read_bytes())["user_origin"]
    with binaries(args.bin_directory) as programs,database(private/"database-url","orange_http_edge_") as (_,url),tempfile.TemporaryDirectory() as tmp:
        root=Path(tmp);objects=root/"objects";objects.mkdir(mode=0o700)
        policy=root/"edge.json";ident=root/"principals.json";ident.write_text(json.dumps([dict(owner_id="edge-fixture",token=secrets.token_hex(32))]))
        ident.chmod(0o600)
        u=urlsplit(url);pg=dict(os.environ,PGHOST=u.hostname,PGPORT=str(u.port or 5432),PGUSER=unquote(u.username or ""),PGPASSWORD=unquote(u.password or ""),
                               PGDATABASE=unquote(u.path[1:]),PGCONNECT_TIMEOUT="5")
        def sql(query):
            return subprocess.check_output([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-X","-w","-Atq","-v","ON_ERROR_STOP=1"],
                                          env=pg,input=query,text=True,timeout=10).strip()
        common=dict(PATH=os.defpath,DATABASE_URL=url,ORANGE_ENV="development",ORANGE_HTTP_EDGE_FILE=str(policy),ORANGE_METRICS_BIND="127.0.0.1:0")
        user=dict(common,ORANGE_USER_CONFIG_FILE=str(user_cfg),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=str(objects))
        base_limits=dict(connections=8,connections_per_peer=6,peer_entries=16,requests=2,requests_per_peer=2,uploads=1,uploads_per_peer=1,
                         burst=100,requests_per_second=100,header_seconds=2,body_idle_seconds=2,body_total_seconds=4)
        def set_limits(**values):policy.write_text(json.dumps({**base_limits,**values}))
        roles=[("orange-user-api",user,"User API","/api/v1/session"),("orange-admin-api",dict(common,ORANGE_ADMIN_CONFIG_FILE=str(private/"identity/admin-config.json"),ORANGE_ADMIN_BIND="127.0.0.1:0"),"Admin API","/admin/v1/session"),
               ("orange-api",dict(common,ORANGE_DEV_IDENTITIES_FILE=str(ident),ORANGE_BIND="127.0.0.1:0"),"Orange development API","/api/v1/budgets/edge-fixture")]
        if args.bin_directory is None:
            # Distribution profile deliberately excludes the token-authenticated developer API.
            assert not (programs/"orange-api").exists()
            roles=roles[:2]
        set_limits()
        described=json.loads(subprocess.check_output([programs/"orange-user-api","--describe-config"],env=user,text=True,timeout=10))
        assert described["http_edge"]==base_limits and described["sources"]["http_edge"]=="environment"
        set_limits(burst=2,requests_per_second=1)
        for exe,env,label,path in roles:
            with listening(programs/exe,env,label) as server:
                for n in range(2):
                    status,_,_=call(server,"GET",path,{"X-Forwarded-For":f"192.0.2.{n+1}"})
                    assert status in (401,404),(exe,status)
                refusal(call(server,"GET",path,{"Forwarded":"for=192.0.2.99","X-Forwarded-For":"192.0.2.99"}),429,"HTTP_PEER_RATE_LIMIT")
                probe,healthy=("/healthz",200) if exe=="orange-api" else ("/livez",204)
                assert call(server,"GET",probe)[0]==healthy,exe
                time.sleep(1.05)
                assert call(server,"GET",path)[0] in (401,404)
        set_limits(connections_per_peer=2)
        with listening(programs/"orange-user-api",user,"User API") as server:
            socks=[]
            try:
                for _ in range(2):
                    address=urlsplit(server)
                    sock=socket.create_connection((address.hostname,address.port),timeout=5);socks.append(sock)
                # One silent connection and one ordinary request paused before its header terminator.
                socks[1].sendall(b"GET /livez HTTP/1.1\r\nHost: localhost\r\n")
                try:result=call(server,"GET","/livez")
                except (RemoteDisconnected,ConnectionResetError,BrokenPipeError):pass
                else:raise AssertionError(("connection limit was not enforced",result[0]))
                for s in socks:
                    data=s.recv(1024)
                    assert not data or data.startswith(b"HTTP/1.1 408"),data[:40]
                assert call(server,"GET","/livez")[0]==204
            finally:
                for s in socks:s.close()
        set_limits()
        with listening(programs/"orange-user-api",user,"User API") as server:
            curl="/usr/bin/curl" if Path("/usr/bin/curl").is_file() else shutil.which("curl")
            result=subprocess.check_output([curl,"-fsS","--noproxy","*","--max-time","5","--http2-prior-knowledge","-o",os.devnull,
                                            "-w","%{http_version} %{http_code}",server+"/livez"],text=True)
            assert result=="2 204",result
            team=str(uuid.uuid4());sql(f"INSERT INTO owners(owner_id) VALUES('{team}'); INSERT INTO organizations(organization_id,name) VALUES('{team}','Edge upload fixture');")
            def member():
                actor=str(uuid.uuid4());token,csrf=secrets.token_hex(32),secrets.token_hex(32)
                sql(f"""INSERT INTO owners(owner_id) VALUES('{actor}');
                    INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{actor}','edge-fixture','{actor}','{actor}');
                    INSERT INTO memberships(organization_id,user_id,role) VALUES('{team}','{actor}','member');
                    INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                    SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{uuid.uuid4()}','{actor}','{csrf}',t,t+900,t+1800 FROM (SELECT extract(epoch FROM now())::bigint t) clk""")
                return {"Cookie":"__Host-orange-user="+token,"Origin":origin,"X-CSRF-Token":csrf,"Content-Type":"application/json"}
            one,two=member(),member();blob=b'{"sample":"local"}';digest=hashlib.sha256(blob).hexdigest()
            path=f"/api/v1/owners/{team}/uploads"
            def upload(h):
                key=str(uuid.uuid4());headers={**h,"Idempotency-Key":key}
                meta=json_call(server,"POST",path,headers,dict(upload_id=key,sha256=digest,size_bytes=str(len(blob)),media_type="application/json"))
                assert meta["state"]=="staging"
                return key,headers,meta["artifact_id"]
            a,ah,aid=upload(one);b,bh,bid=upload(two)
            count="SELECT json_build_array((SELECT count(*) FROM jobs),(SELECT count(*) FROM ledger_transactions),(SELECT count(*) FROM outbox))"
            before=sql(count);slow=partial(server,"PUT",path+"/"+a+"/content",ah,blob[:1],len(blob))
            second=None
            try:
                until=time.monotonic()+1.5
                while sql(f"SELECT count(*) FROM artifact_transfers WHERE artifact_id='{aid}' AND state='writing'")!="1":
                    if time.monotonic()>until:raise TimeoutError("Original owned upload did not enter the writer")
                    time.sleep(.02)
                refusal(call(server,"PUT",path+"/"+b+"/content",bh,blob),429,"HTTP_PEER_BUSY")
                assert sql(f"SELECT count(*) FROM artifact_transfers WHERE artifact_id='{bid}'")=="0"
                second=partial(server,"POST","/api/v1/agent/schedules/preview-calendar",{**two,"Idempotency-Key":"calendar"},b"{",2,wait_for_continue=True)
                refusal(call(server,"GET","/api/v1/session",two),429,"HTTP_PEER_BUSY")
                assert call(server,"GET","/readyz")[0]==204
                refusal(received(slow),408,"HTTP_BODY_TIMEOUT")
                refusal(received(second),408,"HTTP_BODY_TIMEOUT")
            finally:
                slow.close()
                if second:second.close()
            assert sql(f"SELECT count(*) FROM artifacts WHERE artifact_id IN ('{aid}','{bid}') AND state='available'")=="0"
            assert sql(count)==before,"refusal and timeout must not publish artifacts or financial events"
            watermark=int(sql("SELECT coalesce(max(event_id),0) FROM outbox"))
            for key,headers in ((a,ah),(b,bh)):
                code,_,raw=call(server,"PUT",path+"/"+key+"/content",headers,blob)
                v=json.loads(raw);assert code==200 and v["state"]=="available" and v["sha256"]==digest,(code,v)
            body=json.dumps(dict(rule=dict(weekdays=[1],first_minute=540,last_minute=540,every_minutes=15),effect="read_only",as_of_utc="2025-02-01T00:00:00Z",limit=1)).encode()
            drip=partial(server,"POST","/api/v1/agent/schedules/preview-calendar",{**one,"Idempotency-Key":"total-deadline"},body[:1],len(body))
            try:
                start=time.monotonic();pos=1
                while not select.select([drip.sock],[],[],.38)[0]:
                    if time.monotonic()-start>6:raise TimeoutError("Total body limit did not fire")
                    drip.send(body[pos:pos+1]);pos+=1
                refusal(received(drip),408,"HTTP_BODY_TIMEOUT");assert pos>4
            finally:drip.close()
            final=json.loads(sql(count));initial=json.loads(before)
            assert final==[initial[0],initial[1],initial[2]+2],(initial,final)
            published=json.loads(sql(f"SELECT json_agg(json_build_array(owner_id,entity_id,event_type) ORDER BY event_id) FROM outbox WHERE event_id>{watermark}"))
            assert published==[[team,aid,"artifact.available"],[team,bid,"artifact.available"]],published
        set_limits(body_idle_seconds=8,body_total_seconds=3)
        invalid=subprocess.run([programs/"orange-user-api","--describe-config"],env=user,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=10)
        assert invalid.returncode!=0 and b"CONFIG_VALUE_INVALID" in invalid.stderr
    print(json.dumps(dict(listener_roles=len(roles),forwarded_header_ignored=True,header_capacity_recovered=True,probe_during_saturation=True,
                          idle_and_total_body_timeouts=2,unadmitted_upload_transfers=0,recovered_uploads=2,financial_facts_unchanged=True,http2=True)),flush=True)


if __name__=="__main__":main()
