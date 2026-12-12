#!/usr/bin/env python3.12
"""Check atomic private key preparation and apply the generated intents through the actual user API."""
import argparse
import concurrent.futures
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
from urllib.parse import unquote, urlsplit
import uuid

from owned_postgres import database
from owner_route_http_fixture import request
from platform_package_smoke import listening

ROOT=Path(__file__).resolve().parents[1]


def command(tool,*args,ok=True):
    result=subprocess.run([sys.executable,"-I",tool,*map(str,args)],capture_output=True,timeout=10)
    assert (result.returncode==0)==ok
    if ok:return json.loads(result.stdout)
    assert not result.stdout and b"oe1." not in result.stderr and b"oa1." not in result.stderr
    return None


def local(tool,folder):
    path=folder/"one.json"
    argv=[sys.executable,"-I",tool,"prepare",path,"--scope","earnings:read","--label","双人值班","--ttl-seconds","300"]
    with concurrent.futures.ThreadPoolExecutor(2) as pool:
        attempts=list(pool.map(lambda _:subprocess.run(argv,capture_output=True,timeout=10),range(2)))
    success,=[r for r in attempts if r.returncode==0]
    failed,=[r for r in attempts if r.returncode!=0]
    raw=path.read_bytes();secret=json.loads(raw)["credential"]
    assert secret.encode() not in success.stdout+success.stderr+failed.stderr and not failed.stdout
    assert stat.S_IMODE(path.stat().st_mode)==0o600
    assert command(tool,"request",path)==json.loads(success.stdout)
    assert command(tool,"withdraw",path)["method"]=="DELETE" and path.read_bytes()==raw
    alias=folder/"linked";alias.symlink_to(path)
    command(tool,"request",alias,ok=False);command(tool,"prepare",alias,"--scope","wallet:read","--label","x","--ttl-seconds","60",ok=False)
    path.chmod(0o644);command(tool,"request",path,ok=False);path.chmod(0o600)
    dup=folder/"duplicate";dup.touch(mode=0o600);dup.write_bytes(raw.replace(b'"version": 1',b'"version": 7, "version": 1'))
    command(tool,"request",dup,ok=False)
    bad=folder/"invalid"
    for label,ttl in [(" trailing",60),("x",59),("x",2592001)]:
        command(tool,"prepare",bad,"--scope","wallet:read","--label",label,"--ttl-seconds",ttl,ok=False)
        assert not bad.exists()
    assert not list(folder.glob(".orange-key-*"))
    print("PASS private atomic publication, unchanged replay, duplicate, linked and public file refusal",flush=True)


def live(tool,work,private,binary):
    cfg=private/"identity/user-config.json"
    site=json.loads(cfg.read_bytes())["user_origin"]
    with database(private/"database-url","orange_key_prep_") as (_,url):
        env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(cfg),
                 ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
        subprocess.run([binary,"--migrate-development"],env=env,stdout=subprocess.DEVNULL,check=True,timeout=90)
        d=urlsplit(url)
        pg=dict(os.environ,PGHOST=d.hostname,PGPORT=str(d.port or 5432),PGDATABASE=d.path[1:],PGUSER=unquote(d.username or ""),PGPASSWORD=unquote(d.password or ""))
        uid=str(uuid.uuid4());cookie=secrets.token_hex(32);csrf=secrets.token_hex(32)
        sql=f"""BEGIN; INSERT INTO owners(owner_id) VALUES('{uid}'); INSERT INTO wallets(owner_id) VALUES('{uid}');
          INSERT INTO users(user_id,subject,issuer,personal_owner_id) VALUES('{uid}','key-prep','fixture','{uid}');
          INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
          SELECT '{hashlib.sha256(cookie.encode()).hexdigest()}','{uuid.uuid4()}','{uid}','{csrf}',t,t+600,t+900
          FROM (SELECT floor(extract(epoch FROM now()))::bigint t)x; COMMIT;"""
        subprocess.run([shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql","-Xqw","-v","ON_ERROR_STOP=1"],
                       input=sql,text=True,env=pg,check=True)
        auth={"Cookie":"__Host-orange-user="+cookie,"X-CSRF-Token":csrf,"Origin":site}
        with listening(binary,{**env,"ORANGE_SERVICE_SCHEMA_MODE":"verify"},"User API") as origin:
            def send(intent,expected=200,session=True):
                h={**(auth if session else {}),**intent["headers"]}
                code,_,raw=request(origin,intent["path"],intent["method"],h,intent.get("body"))
                assert code==expected,(intent["path"],expected,code)
                return json.loads(raw) if raw else None
            def read(key,route,status):
                token=json.loads(key.read_bytes())["credential"]
                code,_,raw=request(origin,"/api/v1/automation/account/"+route,headers={"Authorization":"Bearer "+token})
                assert code==status,(route,code,status)
                if code==200:assert json.loads(raw)["owner_id"]==uid
            for scope,route in [("wallet:read","wallet"),("budgets:read","budgets"),("earnings:read","earnings")]:
                first=work/(route+".json");second=work/(route+"-next.json")
                args=("--scope",scope,"--label","scheduled report","--ttl-seconds","300")
                add=command(tool,"prepare",first,*args)
                send(add,401,False);read(first,route,401)
                original=send(add)
                assert original["scope"]==scope and original["status"]=="active"
                assert send(command(tool,"request",first))==original
                read(first,route,200)
                replace=command(tool,"prepare",second,*args,"--replaces",original["key_id"])
                replaced=send(replace)
                assert replaced==send(command(tool,"request",second))
                read(first,route,401);read(second,route,200)
                withdraw=command(tool,"withdraw",second)
                send(withdraw,204);send(withdraw,204);read(second,route,401)
    print(json.dumps(dict(scopes=3,registrations=3,rotations=3,withdrawals=3,original_intents_replayed=True,
                          unauthenticated_issue_denied=True,old_keys_refused=True,withdrawn_keys_refused=True)),flush=True)


def main():
    p=argparse.ArgumentParser()
    p.add_argument("--tool",type=Path,default=ROOT/"distribution/platform/personal-key.py")
    p.add_argument("--environment",type=Path)
    p.add_argument("--user-api",type=Path)
    args=p.parse_args()
    if bool(args.environment)!=bool(args.user_api):p.error("Supply the User API and its development environment together")
    tool=args.tool.resolve(strict=True)
    with tempfile.TemporaryDirectory() as scratch:
        path=Path(scratch)
        local(tool,path)
        if args.user_api:live(tool,path,args.environment.resolve(strict=True),args.user_api.resolve(strict=True))


if __name__=="__main__":main()
