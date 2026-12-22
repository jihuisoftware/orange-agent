"""Run all three installed SDK drivers against the earnings from two settled development Jobs."""
import hashlib
import json
import os
import secrets
import shutil
import subprocess
import uuid
from urllib.parse import unquote, urlsplit

from account_sdk_acceptance import Clients
from owner_route_http_fixture import request
from platform_package_smoke import listening


def verify(commands, binary, config, database_url):
    clients = Clients(commands)
    db = urlsplit(database_url)
    if db.hostname not in ("localhost", "127.0.0.1","::1") or not db.path.startswith("/orange_text_journeys_"):
        raise ValueError("Private settlement fixture required")
    pg = dict(os.environ, PGHOST=db.hostname, PGPORT=str(db.port or 5432), PGUSER=unquote(db.username or ""),
              PGPASSWORD=unquote(db.password or ""), PGDATABASE=db.path[1:])
    psql = shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
    def sql(statement, **bindings):
        args = [psql, "-XqwAt", "-v","ON_ERROR_STOP=1"]
        for key,value in bindings.items(): args.extend(["-v",key+"="+value])
        return subprocess.check_output(args, input=statement, env=pg, text=True)
    selected = sql("""SELECT json_build_object('job',s.job_id,'owner',s.provider_owner_id,'user',u.user_id,'amount',s.provider_pending::text)
            FROM job_settlements s JOIN users u ON u.personal_owner_id=s.provider_owner_id
            WHERE s.provider_pending>0 ORDER BY s.job_id;""")
    orders = [json.loads(line) for line in selected.splitlines()]
    assert len(orders)==2 and orders[0]["owner"]!=orders[1]["owner"]
    env = dict(PATH=os.defpath, ORANGE_ENV="development", DATABASE_URL=database_url, ORANGE_SERVICE_SCHEMA_MODE="verify",
               ORANGE_USER_CONFIG_FILE=str(config), ORANGE_USER_BIND="127.0.0.1:0", ORANGE_METRICS_BIND="127.0.0.1:0")
    with listening(binary,env,"User API") as origin:
        for index, order in enumerate(orders):
            cookie,csrf = secrets.token_hex(32),secrets.token_hex(32)
            sql("""INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
                   SELECT :'digest',:'sid',:'uid',:'csrf',t,t+600,t+900 FROM (SELECT floor(extract(epoch FROM now()))::bigint t)x;""",
                digest=hashlib.sha256(cookie.encode()).hexdigest(),sid=str(uuid.uuid4()),uid=order["user"],csrf=csrf)
            key = str(uuid.uuid4())
            secret = f"oe1.{key}.{secrets.token_hex(32)}"
            headers = {"Cookie":"__Host-orange-user="+cookie,"Origin":json.loads(config.read_bytes())["user_origin"],
                       "X-CSRF-Token":csrf,"Idempotency-Key":key,"Content-Type":"application/json"}
            registry = "/api/v1/account/earnings-keys/"+key
            code,_,_ = request(origin,registry,"PUT",headers,dict(scope="earnings:read",audience="orange-provider-income-v1",
                         verifier=hashlib.sha256(secret.encode()).hexdigest(),label="SDK settlement test",ttl_seconds=300))
            assert code==200
            read = dict(origin=origin,token=secret,op="earnings",limit=1,strict=True)
            try:
                status,_,raw = request(origin,"/api/v1/account/earnings?limit=1",headers=headers)
                assert status==200
                page=clients.call(read)["value"]
                assert page==json.loads(raw) and page["owner_id"]==order["owner"] and page["user_id"]==order["user"]
                item,=page["data"]
                assert (item["job_id"],item["state"],item["units"])==(order["job"],"pending",order["amount"])
                assert clients.call({**read,"after":item["job_id"]})["value"]["data"]==[]
                refused=clients.call({**read,"after":orders[1-index]["job"]})
                assert refused["error"]=="api" and refused["status"]==422
            finally:
                assert request(origin,registry,"DELETE",headers)[0]==204
            revoked=clients.call(read)
            assert revoked["error"]=="api" and revoked["status"]==401
    return dict(languages=sorted(commands),settled_jobs=2,provider_units=[r["amount"] for r in orders],
                original_scoped_receipts=True,foreign_cursors_refused=True,revoked_keys_refused=True)
