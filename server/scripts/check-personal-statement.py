#!/usr/bin/env python3.12
"""Real scoped logins and a private 129 to 130 upgrade. No billing or release actions."""
import argparse
import json
import os
from pathlib import Path
import runpy
import secrets
import ssl
import subprocess
import sys
import tempfile
import uuid
from urllib.parse import urlencode, urlsplit

from owned_postgres import database
from statement_projection_cases import projections
from platform_package_smoke import listening

ROOT=Path(__file__).resolve().parents[1]
A=runpy.run_path(str(ROOT/"scripts/check-personal-supply.py"))
H=A["H"]
request=H["request"]
PATH=A["BASE"]+"-statement"
PAIR=PATH+"-pairing"


def uid():
    return str(uuid.uuid4())


def login(ctx,account):
    identifier=uid()
    token=f"oh1.{identifier}."+secrets.token_hex(32)
    auth={"Authorization":"Bearer "+token}
    url="/api/v1/auth/desktop-supply-statement?"+urlencode(dict(grant=identifier,verifier=H["digest"](token)))
    proof=H["login"](ctx,url,account)
    assert request(ctx,"GET",PATH,auth)[0]==401
    assert request(ctx,"POST",PAIR,auth,dict(scope="supply:read",proof=proof))[0]==422
    body=dict(scope="supply:statement",proof=proof)
    assert request(ctx,"POST",A["BASE"]+"-pairing",auth,body)[0]==401
    status,_,data=request(ctx,"POST",PAIR,auth,body)
    assert status==200 and json.loads(data)["scope"]=="supply:statement"
    assert request(ctx,"POST",PAIR,auth,body)[0]==401
    return auth


def page(ctx,auth,category="all",after=None):
    query=dict(category=category)
    if after is not None:query["after"]=after
    status,_,body=request(ctx,"GET",PATH+"?"+urlencode(query),auth)
    assert status==200,status
    obj=json.loads(body)
    assert set(obj)=={"user_id","owner_id","scope","category","available","pending","reserved","withdrawable","data","next_cursor"}
    assert obj["scope"]=="supply:statement" and obj["category"]==category and obj["withdrawable"] is False
    assert len(obj["data"])<=16
    for item in obj["data"]:
        assert set(item)=={"reference","category","state","modality","recorded_unix","units","eligible_unix","released_unix"}
        assert str(uuid.UUID(item["reference"],version=4))==item["reference"]
        assert category=="all" or item["category"]==category
    return obj


def incomplete_rows(sql,user,owner,count):
    # Synthetic orphan index references test unconfirmed rendering and cursor
    # isolation without fabricating any settlement, release or approval.
    root=uid()
    sql(f"INSERT INTO budget_roots(root_budget_id,owner_id,scope_id,limit_amount) VALUES('{root}','{owner}','fixture',1)")
    entries=set()
    for _ in range(count):
        quote,job,inv,ref=uid(),uid(),uid(),uid()
        sql(f"""BEGIN;
        INSERT INTO quotes(quote_id,owner_id,root_budget_id,invocation_id,projection_digest,price_version,max_amount,expires_at)
          VALUES('{quote}','{owner}','{root}','{inv}','{'a'*64}','test-only',0,clock_timestamp()+interval '1 hour');
        INSERT INTO jobs(job_id,owner_id,root_budget_id,invocation_id,purpose,quote_id,request_digest,execution_state,
          reserved,held_gift,held_earned,held_purchased,submitting_user_id)
          VALUES('{job}','{owner}','{root}','{inv}','primary','{quote}','{'b'*64}','queued',0,0,0,0,'{user}');
        INSERT INTO personal_supply_entries(reference,job_id,owner_id,user_id,category,modality,recorded_at)
          VALUES('{ref}','{job}','{owner}','{user}','unsuccessful','text','2026-01-01 00:00:00+00');
        COMMIT;""")
        entries.add(ref)
    return entries


def test(ctx,sql,account,old):
    for auth in old:
        assert request(ctx,"GET",PATH,auth)[0]==401
        assert request(ctx,"GET",A["BASE"],auth)[0]==200
    auth=login(ctx,account)
    for route in (A["BASE"],H["WHO"],"/api/v1/automation/account/wallet","/api/v1/automation/account/earnings"):
        assert request(ctx,"GET",route,auth)[0]==401
    assert request(ctx,"PUT",A["BASE"]+"/any",dict(auth,**{"Idempotency-Key":uid()}),{})[0]==401
    for endpoint in ("POST","DELETE","PUT"):
        assert request(ctx,endpoint,PATH,auth)[0]==405
    for suffix in ("?owner=other","?category=unknown","?after=bad","?category=all&category=all","?after="+uid()):
        assert request(ctx,"GET",PATH+suffix,auth)[0]==422
    assert request(ctx,"GET",PATH,dict(auth,Cookie="unauthorized=1"))[0]==401
    assert request(ctx,"GET",PATH,dict(auth,Origin=H["SITE"]))[0]==401
    result=page(ctx,auth)
    assert result["data"]==[] and result["available"]==result["reserved"]==result["pending"]=="0"
    user,owner=[str(uuid.UUID(result[k])) for k in ("user_id","owner_id")]
    assert all(item["Authorization"]!=auth["Authorization"] for item in old)
    print("PASS 129 to 130, no existing supply grant widened, independent OIDC statement and no write or wallet permissions",flush=True)
    # A personal balance fixture is not a payment or an approval.
    sql(f"UPDATE wallets SET earned=9007199254740993,reserved_earned=18,pending_earned=93 WHERE owner_id='{owner}'")
    rows=incomplete_rows(sql,user,owner,18)
    outsider,foreign=uid(),uid()
    sql(f"INSERT INTO owners(owner_id) VALUES('{foreign}'); INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{outsider}','fixture','other','{foreign}')")
    hidden,=incomplete_rows(sql,outsider,foreign,1)
    first=page(ctx,auth)
    assert [first[k] for k in ("available","reserved","pending")]==["9007199254740993","18","93"]
    assert len(first["data"])==16 and first["next_cursor"]==first["data"][-1]["reference"]
    last=page(ctx,auth,after=first["next_cursor"])
    assert len(last["data"])==2 and last["next_cursor"] is None
    all_items=first["data"]+last["data"]
    assert [v["reference"] for v in all_items]==sorted(rows,reverse=True)
    assert all(v["state"]=="unconfirmed" and v["units"] is None and v["released_unix"] is None for v in all_items)
    assert page(ctx,auth,"delivered")["data"]==[]
    for cursor in (hidden,first["next_cursor"]):
        assert request(ctx,"GET",PATH+"?category=delivered&after="+cursor,auth)[0]==422
    assert request(ctx,"GET",PATH+"?after="+hidden,auth)[0]==422
    assert page(ctx,auth,"unsuccessful")["data"]==first["data"]
    assert request(ctx,"DELETE",PAIR,auth)[0]==204 and request(ctx,"GET",PATH,auth)[0]==401
    renewed=login(ctx,account)
    assert page(ctx,renewed)["data"]==first["data"]
    sql(f"UPDATE users SET active=false WHERE user_id='{user}';UPDATE users SET active=true WHERE user_id='{user}'")
    assert request(ctx,"GET",PATH,renewed)[0]==401
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
    assert sql("SELECT count(*) FROM job_settlements")=="0"
    print("PASS exact balances beyond 2^53, no credit from missing evidence, tied timestamps, owner and filter cursors, revocation and no resurrection",flush=True)


def main():
    if not __debug__:raise RuntimeError("Assertions required")
    parser=argparse.ArgumentParser()
    for opt in ["environment","server-binary","prior","desktop"]:parser.add_argument("--"+opt,type=Path,required=True)
    parser.add_argument("--ingress",type=Path,default=ROOT/"distribution/personal/job-ingress.py")
    a=parser.parse_args()
    cfg=a.environment/"identity/user-config.json"
    identity=json.loads(cfg.read_bytes())
    assert (identity["issuer"],identity["client_id"],identity["user_origin"],identity["environment"])==(H["ISSUER"],"orange-user",H["SITE"],"dev")
    account=cfg.with_name("fixture.json")
    with tempfile.TemporaryDirectory(prefix="statement-") as temp,database(a.environment/"database-url","orange_statement_") as (_,url):
        sql=H["database_client"](url)
        env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(cfg),ORANGE_USER_BIND="127.0.0.1:0")
        tls=Path(temp)/"tls"
        subprocess.run([sys.executable,"-B",a.desktop/"scripts/prepare-personal-account-dev-tls.py","--output",tls],check=True)
        history="SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=129 AND success ORDER BY version"
        with listening(a.prior,env,"User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations")=="129"
            previous=sql(history)
            old=[A["connect"](api,account,scope)[0] for scope in ("supply","supply-control","supply-settings","supply-interrupt")]
        with listening(a.server_binary,env,"User API") as api,runpy.run_path(str(a.ingress))["running"](tls,urlsplit(api).port):
            assert previous==sql(history) and sql("SELECT max(version) FROM _sqlx_migrations")=="130"
            projections(sql)
            test(ssl.create_default_context(cafile=str(tls/"ca.pem")),sql,account,old)


if __name__=="__main__":main()
