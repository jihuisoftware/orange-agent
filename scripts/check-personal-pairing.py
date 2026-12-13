#!/usr/bin/env python3.12
"""Exercise only the development personal job login, via a loopback Keycloak test user."""
import argparse
import base64
import tarfile
import concurrent.futures
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import runpy
import ssl
import secrets
import shutil
import subprocess
import sys
import tempfile
import uuid
from urllib.parse import urlsplit,unquote,urlencode,parse_qs

from owned_postgres import database
from platform_package_smoke import listening

SITE="https://127.0.0.1:43122"
ISSUER="http://127.0.0.1:44180/realms/orange-dev"
START="/api/v1/auth/desktop-job"
PAIR="/api/v1/automation/job-pairing"
WHO="/api/v1/automation/job-recovery"


def digest(text):
    return hashlib.sha256(text.encode("ascii")).hexdigest()


def sign_in(location,fixture):
    params=parse_qs(urlsplit(location).query)
    if not location.startswith(ISSUER+"/protocol/openid-connect/auth?"):
        raise ValueError("Unexpected identity provider")
    assert params["client_id"]==["orange-user"] and params["redirect_uri"]==[SITE+"/api/v1/auth/callback"]
    assert params["code_challenge_method"]==["S256"]
    root=Path(__file__).resolve().parents[1]
    archive=root/".local/login-fixture/playwright-core-1.62.1.tgz"
    contents=archive.read_bytes()
    if base64.b64encode(hashlib.sha512(contents).digest()).decode()!="wPYSwEBJY9GHraISXqyqtx0na0LpO3XEX7jNDhntbex7tzUS7kLnZsOlFruFJB4Hi/rhDMjXGqHewDZ68nYZVw==":
        raise ValueError("Unexpected personal browser driver")
    node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
    assert subprocess.check_output([node,"--version"],text=True).strip()=="v22.23.2"
    with tempfile.TemporaryDirectory(prefix="orange-personal-login-") as tmp:
        import io
        with tarfile.open(fileobj=io.BytesIO(contents)) as package:
            package.extractall(tmp,filter="data")
        payload=dict(authorization=location,fixture=str(fixture),tools=tmp)
        proc=subprocess.run([node,root/"scripts/keycloak_personal_flow.mjs"],input=json.dumps(payload),
            text=True,capture_output=True,timeout=60)
        if proc.returncode!=0:
            stages=re.findall(r"^STAGE (launch|authorization|form|login|submit|callback|complete)$",proc.stderr,re.M)
            raise RuntimeError("Personal Chrome flow failed at "+str(stages))
        path=proc.stdout
    if not path.startswith("/api/v1/auth/callback?") or parse_qs(urlsplit(path).query).get("state")!=params["state"]:
        raise RuntimeError("Wrong callback")
    return path


def request(api,method,path,headers=None,body=None):
    if isinstance(api,ssl.SSLContext):
        connection=http.client.HTTPSConnection("127.0.0.1",43122,context=api,timeout=15)
    else:
        endpoint=urlsplit(api)
        assert endpoint.hostname=="127.0.0.1" and path.startswith("/api/v1/")
        connection=http.client.HTTPConnection(endpoint.hostname,endpoint.port,timeout=15)
    try:
        hdr=dict(headers or {})
        if body is not None:hdr["Content-Type"]="application/json"
        connection.request(method,path,None if body is None else json.dumps(body),hdr)
        r=connection.getresponse()
        reply=r.read(65537)
        assert r.headers.get_all("Cache-Control") and set(r.headers.get_all("Cache-Control"))=={"no-store"}
        return r.status,r.headers,reply
    finally:
        connection.close()


def login(api,path,account,check_flow=False,sql=None):
    status,h,_=request(api,"GET",path)
    assert status==303
    flow=h["Set-Cookie"].split(";",1)[0]
    assert flow.startswith("__Host-orange-user-flow=")
    if sql:
        # The legacy browser-only lookup cannot consume a desktop challenge,
        # even if a previous server remains online behind the same origin.
        browser=flow.split("=",1)[1]
        state=parse_qs(urlsplit(h["Location"]).query)["state"][0]
        assert sql(f"SELECT count(*) FROM user_auth_flows WHERE state_hash='{digest(state)}' AND browser_hash='{digest(browser)}'")=="0"
        assert sql(f"SELECT count(*) FROM user_auth_flows WHERE state_hash='{digest(state)}' AND browser_hash='{digest('desktop-job/v1/'+browser)}'")=="1"
    callback=sign_in(h["Location"],account)
    if check_flow:
        assert request(api,"GET",callback)[0]==401
    if isinstance(api,ssl.SSLContext):flow="unused=ignored; "+flow+"; ignored=another"
    status,headers,raw=request(api,"GET",callback,{"Cookie":flow})
    assert status==200 and headers["Content-Type"].startswith("text/plain"),status
    assert len(headers.get_all("Set-Cookie"))==1 and headers["Set-Cookie"].startswith("__Host-orange-user-flow=;")
    assert "frame-ancestors 'none'" in headers["Content-Security-Policy"]
    assert "Location" not in headers and b"__Host-orange-user=" not in raw and b"oj1." not in raw
    assert parse_qs(urlsplit(path).query)["grant"][0].encode() in raw
    code,=re.findall(r"^[0-9a-f]{32}$",raw.decode(),re.MULTILINE)
    if check_flow:
        assert request(api,"GET",callback,{"Cookie":flow})[0]==401
    return code


def database_client(url):
    db=urlsplit(url)
    assert db.hostname=="127.0.0.1"
    pg=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port),PGUSER=unquote(db.username),
        PGPASSWORD=unquote(db.password or ""),PGDATABASE=db.path[1:])
    def sql(query):
        return subprocess.run([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql",
            "-X","-w","-qAt","-v","ON_ERROR_STOP=1"],input=query,text=True,env=pg,stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,check=True,timeout=20).stdout.strip()
    return sql


def challenge():
    gid=str(uuid.uuid4())
    token=f"oj1.{gid}.{secrets.token_hex(32)}"
    return gid,token,START+"?"+urlencode(dict(grant=gid,verifier=digest(token)))


def test_api(api,sql,account):
    gid,key,path=challenge()
    assert request(api,"GET",path+"&extra=yes")[0]==422
    proof=login(api,path,account,True,sql)
    auth={"Authorization":"Bearer "+key}
    body=dict(scope="jobs:read",proof=proof)
    assert request(api,"GET",WHO,auth)[0]==401
    assert sql("SELECT count(*) FROM personal_job_grants")=="0"
    assert sql(f"SELECT proof_hash FROM personal_job_pairings WHERE pairing_id='{gid}'")==digest(proof)
    assert request(api,"POST",PAIR,dict(auth,Origin=SITE),body)[0]==401
    assert request(api,"POST",PAIR,dict(auth,Cookie="unused=1"),body)[0]==401
    assert request(api,"POST",PAIR,auth,dict(body,scope="wallet:read"))[0]==422
    assert request(api,"POST",PAIR,auth,dict(body,owner="other"))[0]==422
    assert request(api,"POST",PAIR,auth,dict(body,proof=secrets.token_hex(16)))[0]==401
    assert request(api,"POST",PAIR,{"Authorization":"Bearer "+challenge()[1]},body)[0]==401
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        futures=[pool.submit(request,api,"POST",PAIR,auth,body) for _ in range(2)]
        replies=[f.result() for f in futures]
    assert sorted(r[0] for r in replies)==[200,401]
    success,=[r for r in replies if r[0]==200]
    assert set(json.loads(success[2]))=={"grant_id","scope","expires_unix"}
    assert json.loads(success[2])["grant_id"]==gid
    assert request(api,"GET",WHO,auth)[0]==200
    assert request(api,"POST",PAIR,auth,body)[0]==401
    assert sql(f"SELECT accepted AND proof_hash IS NULL FROM personal_job_pairings WHERE pairing_id='{gid}'")=="t"
    assert sql("SELECT count(*) FROM personal_job_grants WHERE expires_unix<=created_unix+600 AND NOT revoked")=="1"
    for _ in range(2):assert request(api,"DELETE",PAIR,auth)[0]==204
    assert request(api,"GET",WHO,auth)[0]==401
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
    print("PASS real local OIDC and PKCE, flow cookie isolation, explicit scoped proof, one concurrent winner and confirmed disconnect",flush=True)
    for case in ("expired","cancelled","disabled"):
        gid,key,path=challenge()
        proof=login(api,path,account)
        auth={"Authorization":"Bearer "+key}
        if case=="expired":
            sql(f"UPDATE personal_job_pairings SET expires_unix=0 WHERE pairing_id='{gid}'")
        elif case=="cancelled":
            assert request(api,"DELETE",PAIR,auth)[0]==204
        else:
            sql("UPDATE users SET active=false; UPDATE users SET active=true;")
        assert request(api,"POST",PAIR,auth,dict(proof=proof,scope="jobs:read"))[0]==401
        assert request(api,"GET",WHO,auth)[0]==401
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
    print("PASS expired, cancelled and disabled-then-restored pairings remain unauthorized",flush=True)
    # The unchanged personal session API still uses the original cookie
    # lookup. Do not follow its redirect or interact with a frontend.
    code,h,_=request(api,"GET","/api/v1/auth/start")
    assert code==303
    cookie=h["Set-Cookie"].split(";",1)[0]
    path=sign_in(h["Location"],account)
    status,headers,_=request(api,"GET",path,{"Cookie":cookie})
    assert status==303
    web,=[v.split(";",1)[0] for v in headers.get_all("Set-Cookie") if v.startswith("__Host-orange-user=")]
    assert request(api,"GET","/api/v1/session",{"Cookie":web})[0]==200
    assert request(api,"GET",WHO,{"Cookie":web})[0]==401
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
    print("PASS desktop flow separated from ordinary personal login; cookie alone cannot query a job grant",flush=True)


def test_tls_ingress(api,account,tool,desktop):
    ingress=runpy.run_path(str(tool))
    with tempfile.TemporaryDirectory(prefix="orange-login-gateway-") as scratch:
        tls=Path(scratch)/"tls"
        subprocess.run([sys.executable,"-B",desktop/"scripts/prepare-personal-account-dev-tls.py","--output",tls],check=True)
        ctx=ssl.create_default_context(cafile=str(tls/"ca.pem"))
        for port in (80,43122,65536):
            try:ingress["settings"](tls,port)
            except ValueError:pass
            else:raise AssertionError("Invalid target accepted")
        with ingress["running"](tls,urlsplit(api).port) as listener:
            for path in ("/","/metrics","/api/v1/session","/api/v1/auth/start","/api/v1/account/api-keys",
                         "/api/v1/automation/job-recovery/owners/one/jobs/two/result"):
                assert request(ctx,"GET",path)[0]==404,path
            assert request(ctx,"POST",WHO)[0]==405
            assert request(ctx,"GET",WHO,{"Host":"other.invalid"})[0]==421
            gid,token,path=challenge()
            proof=login(ctx,path,account)
            auth={"Authorization":"Bearer "+token}
            assert request(ctx,"GET",WHO,auth)[0]==401
            assert request(ctx,"POST",PAIR,auth,dict(proof=proof,scope="jobs:read"))[0]==200
            assert request(ctx,"GET",WHO,auth)[0]==200
            assert request(ctx,"DELETE",PAIR,auth)[0]==204
            assert request(ctx,"GET",WHO,auth)[0]==401
            assert listener.poll() is None
    print("PASS local HTTPS ingress, TLS login handoff and precisely scoped personal routes",flush=True)


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--environment",type=Path,required=True)
    cli.add_argument("--server-binary",type=Path,required=True)
    cli.add_argument("--previous-api",type=Path)
    cli.add_argument("--desktop",type=Path)
    cli.add_argument("--bridge",type=Path)
    cli.add_argument("--ingress",type=Path)
    args=cli.parse_args()
    private=args.environment.resolve(strict=True)
    cfg=private/"identity/user-config.json"
    profile=json.loads(cfg.read_bytes())
    if (profile["issuer"],profile["user_origin"],profile["client_id"],profile["environment"])!=(ISSUER,SITE,"orange-user","dev"):
        raise ValueError("Dedicated local user config required")
    account=private/"identity/fixture.json"
    def server_env(url):
        return dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(cfg),
                    ORANGE_USER_BIND="127.0.0.1:0")
    if args.previous_api:
        with database(private/"database-url","orange_login_conflict_") as (_,url):
            sql=database_client(url)
            subprocess.run([args.previous_api,"--migrate-development"],env=server_env(url),check=True)
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="115"
            sql("UPDATE _sqlx_migrations SET checksum=decode(repeat('00',48),'hex') WHERE version=115")
            refused=subprocess.run([args.server_binary,"--migrate-development"],env=server_env(url),capture_output=True,timeout=45)
            assert refused.returncode and sql("SELECT to_regclass('public.personal_job_pairings') IS NULL")=="t"
            print("PASS incompatible schema 115 refused before new DDL",flush=True)
    with database(private/"database-url","orange_job_login_") as (_,url):
        sql=database_client(url)
        if args.previous_api:
            subprocess.run([args.previous_api,"--migrate-development"],env=server_env(url),check=True)
            before=sql("SELECT version,encode(checksum,'hex') FROM _sqlx_migrations ORDER BY version")
        with listening(args.server_binary,server_env(url),"User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations WHERE success")=="129"
            if args.previous_api:
                assert before==sql("SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=115 ORDER BY version")
            test_api(api,sql,account)
            if args.ingress:
                test_tls_ingress(api,account,args.ingress,args.desktop)
            if args.desktop:
                sys.path.insert(0,str(args.desktop.resolve(strict=True)/"scripts"))
                from job_login_acceptance import qualify
                qualify(api,sql,lambda path:login(api,path,account),args.bridge)


if __name__=="__main__":
    if not __debug__:raise RuntimeError("Assertions required")
    main()
