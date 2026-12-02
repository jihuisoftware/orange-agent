"""Exercise the configured HTTPS boundary using real session-scoped jobs and versioned artifact bytes."""
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import ssl
import subprocess
import tempfile
from urllib.parse import unquote,urlsplit
import uuid

from acceptance_origins import reserve_origins
from owned_postgres import database
from platform_package_smoke import listening
from platform_test_pki import prepare

ROOT=Path(__file__).resolve().parents[1]


def verify(args,server,free_ports,fetch):
    private=args.environment.resolve(strict=True);platform=args.platform.resolve(strict=True)
    user_cfg=private/"identity/user-config.json";admin_cfg=private/"identity/admin-config.json"
    user_origin=json.loads(user_cfg.read_bytes())["user_origin"];admin_origin=json.loads(admin_cfg.read_bytes())["admin_origin"]
    user_port=urlsplit(user_origin).port;admin_port=urlsplit(admin_origin).port
    assert user_origin==f"https://127.0.0.1:{user_port}" and admin_origin==f"https://127.0.0.1:{admin_port}" and user_port!=admin_port
    reserve_origins(user_port,admin_port)
    with tempfile.TemporaryDirectory() as tmp,database(private/"database-url","orange_ingress_") as (_,url),ExitStack() as services:
        root=Path(tmp).resolve();tls=root/"pki";tls.mkdir(mode=0o700);prepare(tls)
        objects=root/"objects";objects.mkdir(mode=0o700)
        ctx=ssl.create_default_context(cafile=str(tls/"host-ca.pem"))
        env={"PATH":os.defpath,"ORANGE_ENV":"development","DATABASE_URL":url}
        user=services.enter_context(listening(platform/"bin/orange-user-api",dict(env,ORANGE_USER_CONFIG_FILE=str(user_cfg),ORANGE_USER_BIND="127.0.0.1:0",ORANGE_ARTIFACT_ROOT=str(objects)),"User API"))
        admin=services.enter_context(listening(platform/"bin/orange-admin-api",dict(env,ORANGE_ADMIN_CONFIG_FILE=str(admin_cfg),ORANGE_ADMIN_BIND="127.0.0.1:0"),"Admin API"))
        doc={"version":1,"environment":"development"}
        for name,front,upstream,path in (("web",user_port,user,args.web),("admin",admin_port,admin,args.admin)):
            doc[name]={"https_port":front,"api_port":urlsplit(upstream).port,"release_dir":str(path.resolve()),"certificate":str(tls/"gateway.pem"),
                       "private_key":str(tls/"gateway.key"),"manifest_sha256":hashlib.sha256((path/"manifest.json").read_bytes()).hexdigest()}
        services.enter_context(server(root,args.tool.resolve(),doc))
        pg=urlsplit(url);psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
        def sql(statement):
            return subprocess.check_output([psql,"-X","-w","-Atq","-v","ON_ERROR_STOP=1"],input=statement,text=True,timeout=12,env=dict(os.environ,
                PGHOST=pg.hostname,PGUSER=unquote(pg.username),PGDATABASE=pg.path[1:],PGPORT=str(pg.port or 5432),PGPASSWORD=unquote(pg.password or ""))).strip()
        def actor():
            owner=str(uuid.uuid4());token=secrets.token_hex(32);sid=str(uuid.uuid4());csrf=secrets.token_hex(32)
            sql(f"""BEGIN;
                INSERT INTO owners(owner_id) VALUES('{owner}');
                INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{owner}','local-fixture','{owner}','{owner}');
                INSERT INTO wallets(owner_id,gift) VALUES('{owner}',100);
                INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{sid}','{owner}','{csrf}',t,t+600,t+1200 FROM
                (SELECT extract(epoch FROM now())::bigint t) fixture; COMMIT;""")
            return owner,token,{"Cookie":"__Host-orange-user="+token,"Origin":user_origin,"X-CSRF-Token":csrf}
        owner,token,headers=actor();_,foreign,other=actor()
        budget,quote,inv,key,upload=(str(uuid.uuid4()) for _ in range(5))
        digest="a"*64
        sql(f"""BEGIN; INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{budget}','{owner}','fixture',100);
                INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
                VALUES('{quote}','{owner}','{budget}','{inv}','{digest}','development-ingress-v1',5,clock_timestamp()+interval '5 minutes'); COMMIT;""")
        prefix="/api/v1/owners/"+owner
        def post(path,key,data):
            status,body,_=fetch(ctx,user_port,path,{**headers,"Content-Type":"application/json","Idempotency-Key":key},"POST",json.dumps(data))
            assert status==200,(path,status,body[:120])
            return json.loads(body)
        job=post(prefix+"/jobs",key,{"root_budget_id":budget,"invocation_id":inv,"purpose":"primary","quote_id":quote,"request_projection_digest":digest})["job_id"]
        original=b"owned development ingress content";hashed=hashlib.sha256(original).hexdigest()
        grant=post(prefix+"/uploads",upload,{"upload_id":upload,"media_type":"text/plain","size_bytes":str(len(original)),"sha256":hashed})
        content=prefix+"/uploads/"+upload+"/content"
        status,body,_=fetch(ctx,user_port,content,{**headers,"Idempotency-Key":upload,"Content-Type":"application/octet-stream"},"PUT",original)
        assert status==200 and json.loads(body)["state"]=="available",(status,body[:120])
        read=content+"?version_id="+grant["version_id"]
        assert fetch(ctx,user_port,read,headers)[:2]==(200,original)
        status,body,_=fetch(ctx,user_port,read,other)
        assert status in (403,404) and original not in body
        assert fetch(ctx,admin_port,read,headers)[0]==404
        assert fetch(ctx,user_port,"/admin/v1/session",headers)[0]==404
        node=Path.home()/".nvm/versions/node/v22.23.2/bin/node"
        data={"site":user_origin,"owner":owner,"job":job,"own":token,"foreign":foreign,"web_repo":str(args.web_repo.resolve(strict=True))}
        out=subprocess.check_output([node,ROOT/"scripts/browser_ingress_socket.mjs"],input=json.dumps(data),text=True,timeout=65)
        assert json.loads(out)=={"authorized_job_socket":True,"foreign_socket_opened":False}
        assert sql(f"SELECT count(*) FROM jobs WHERE owner_id='{owner}'")=="1"
        print("PASS live Chrome WSS job snapshot, refused foreign subscription, authorized object bytes and isolated Admin HTTPS",flush=True)
