#!/usr/bin/env python3.12
"""Personal-only financial projections, real local OIDC, HTTPS and isolated PostgreSQL ledger fixtures."""
import argparse
import concurrent.futures
import shutil
import time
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
from urllib.parse import urlencode,urlsplit,unquote
from owned_postgres import database
from platform_package_smoke import listening

ROOT=Path(__file__).resolve().parents[1]
A=runpy.run_path(str(ROOT/"scripts/check-personal-supply.py"))
H=A["H"]
request=H["request"]
BASE="/api/v1/automation/wallet-activity"
PAIR=BASE+"-pairing"


def uid():
    return str(uuid.uuid4())


def login(ctx,fixture):
    grant=uid()
    key=f"ov1.{grant}."+secrets.token_hex(32)
    auth={"Authorization":"Bearer "+key}
    path="/api/v1/auth/desktop-wallet-activity?"+urlencode(dict(grant=grant,verifier=H["digest"](key)))
    proof=H["login"](ctx,path,fixture)
    assert request(ctx,"GET",BASE,auth)[0]==401
    assert request(ctx,"POST",PAIR,auth,dict(scope="checkout:test",proof=proof))[0]==422
    status,_,response=request(ctx,"POST",PAIR,auth,dict(scope="wallet:activity",proof=proof))
    assert status==200 and json.loads(response)["scope"]=="wallet:activity"
    assert request(ctx,"POST",PAIR,auth,dict(scope="wallet:activity",proof=proof))[0]==401
    return auth


def post(tx,owner,key,lines):
    assert sum(lines.values())==0
    values=",".join(f"('{tx}','{account}',{amount})" for account,amount in lines.items())
    return f"""INSERT INTO ledger_transactions(transaction_id,business_key,owner_id,created_at)
        VALUES('{tx}','{key}','{owner}','2026-12-01 00:00:00+00');
        INSERT INTO ledger_entries(transaction_id,account,amount) VALUES {values};"""


def fixtures(sql,user,owner):
    # Fixed test values only. No workflow is approved or executed here.
    assert str(uuid.UUID(user))==user and str(uuid.UUID(owner))==owner
    other=owner+":peer"
    order=uid()
    transaction=uid()
    job=uid()
    stmts=["BEGIN;",f"""INSERT INTO owners(owner_id) VALUES('{other}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{uid()}','wallet-fixture','peer','{other}');
        INSERT INTO wallets(owner_id,gift) VALUES('{other}',99);
        INSERT INTO test_credit_offers VALUES('acct_fixture','pack','price_fixture','usd',500,1000,true);
        INSERT INTO test_checkout_orders(order_id,owner_id,requester_id,merchant_id,offer_id,terms_digest,state,
            dispatched_at,session_id,dispatch_binding) VALUES('{order}','{owner}','{user}','acct_fixture','pack',
            repeat('c',64),'credited',clock_timestamp(),'cs_test_private',repeat('b',32));
        UPDATE wallets SET gift=9007199254740993,purchased=1000 WHERE owner_id='{owner}';""",
        post(transaction,owner,"test-checkout:"+order,{owner+":purchased:available":1000,"stripe-test:acct_fixture:clearing":-1000}),
        f"""INSERT INTO test_credit_fulfillments(order_id,session_id,payment_intent,charge_id,owner_id,amount_minor,currency,microcredits,transaction_id)
            VALUES('{order}','cs_test_private','pi_private','ch_private','{owner}',500,'usd',1000,'{transaction}');""",
        post(uid(),other,"peer-fixture",{other+":gift:available":99,"internal:gift":-99}),
        post(uid(),owner,"reserve:"+job,{owner+":gift:available":-125,owner+":gift:reserved":125}),
        post(uid(),owner,"release:"+job,{owner+":gift:available":125,owner+":gift:reserved":-125})]
    for n in range(19):
        amount=1 if n else 9007199254740993-18
        stmts.append(post(uid(),owner,"grant:"+uid(),{owner+":gift:available":amount,"internal:grant":-amount}))
    for state in ["failed","cancelled","succeeded","unknown"]:
        refund,case=uid(),uid()
        held=post(uid(),owner,"test-refund-hold:"+refund,{owner+":purchased:available":-100,owner+":purchased:refund-held":100})
        stmts.append(f"""INSERT INTO reconciliation_cases(case_id,owner_id,environment,business_ref,state,next_check_at)
             VALUES('{case}','{owner}','dev','test-refund:{refund}','open',1);
             INSERT INTO test_refund_orders(refund_id,order_id,owner_id,requester_id,case_id,currency,amount_minor,held_units,prior_minor,target_version,state)
             VALUES('{refund}','{order}','{owner}','{user}','{case}','usd',50,100,{50 if state=='unknown' else 0},'{H["digest"](refund)}','{state}');
             UPDATE test_purchase_lots SET available=available-100,refund_held=refund_held+100 WHERE order_id='{order}';
             UPDATE wallets SET purchased=purchased-100,reserved_purchased=reserved_purchased+100 WHERE owner_id='{owner}';
             {held}""")
        if state=="unknown":
            continue
        tx=uid()
        returned=0 if state=="succeeded" else 100
        recipient=owner+":purchased:available" if returned else "stripe-test:acct_fixture:clearing"
        stmts.append(post(tx,owner,"test-refund-end:"+refund,{owner+":purchased:refund-held":-100,recipient:100}))
        stmts.append(f"""INSERT INTO test_refund_receipts(refund_id,outcome,transaction_id) VALUES('{refund}','{state}','{tx}');
            UPDATE test_purchase_lots SET available=available+{returned},refund_held=refund_held-100,refunded=refunded+{100-returned} WHERE order_id='{order}';
            UPDATE wallets SET purchased=purchased+{returned},reserved_purchased=reserved_purchased-100 WHERE owner_id='{owner}';""")
    sql("\n".join(stmts+["COMMIT;"]))
    return other,order,job


def page(ctx,auth,category="all",cursor=None):
    query={"category":category}
    if cursor:query["after"]=cursor
    code,_,data=request(ctx,"GET",BASE+"?"+urlencode(query),auth)
    assert code==200, (code,data[:100] if code!=200 else None)
    return json.loads(data)


def snapshot(sql):
    return sql("""SELECT owner_id,gift,purchased,reserved_purchased FROM wallets ORDER BY owner_id;
        SELECT transaction_id,account,amount FROM ledger_entries ORDER BY transaction_id,account;
        SELECT order_id,available,refunded,refund_held FROM test_purchase_lots ORDER BY order_id;""")


def exercise(ctx,sql,fixture,legacy,owner,user,other,order,job):
    auth=login(ctx,fixture)
    assert request(ctx,"GET",BASE,legacy)[0]==401
    assert request(ctx,"GET",A["BASE"],auth)[0]==401
    assert request(ctx,"POST",BASE,auth,{})[0]==405
    assert request(ctx,"GET",BASE+"?owner_id="+owner,auth)[0]==422
    for extra in ({"Origin":H["SITE"]},{"Cookie":"unused=x"}):
        assert request(ctx,"GET",BASE,auth|extra)[0]==401
    for query in ("after=bad","category=invalid","category=all&category=refunds"):
        assert request(ctx,"GET",BASE+"?"+query,auth)[0]==422
    peer=sql(f"SELECT reference FROM personal_wallet_activity WHERE owner_id='{other}'")
    assert request(ctx,"GET",BASE+"?after="+str(uuid.UUID(peer)),auth)[0]==404
    first=page(ctx,auth)
    assert first["scope"]=="wallet:activity" and first["owner_id"]==owner and first["user_id"]==user
    assert first["balances"]==dict(gift="9007199254740993",earned="0",purchased="800",reserved_gift="0",
                                  reserved_earned="0",reserved_purchased="100",refund_held="100",pending_earned="0")
    assert len(first["data"])==16 and first["next_cursor"]==first["data"][-1]["reference"]
    second=page(ctx,auth,cursor=first["next_cursor"])
    assert second["next_cursor"] is None and len(second["data"])==13
    data=first["data"]+second["data"]
    assert len({v["reference"] for v in data})==29
    assert len({v["recorded_unix"] for v in data})==1
    for key in [job,other,"case_id","transaction_id","business_key","acct_fixture","cs_test_private","pi_private","ch_private","checkout_url"]:
        assert key not in json.dumps(data)
    for row in data:
        assert int(row["net_microcredits"])==sum(int(d["delta"]) for d in row["changes"])
    purchase,=[r for r in data if r["kind"]=="purchase"]
    assert purchase["order_id"]==order and purchase["net_microcredits"]=="1000"
    hold,=[r for r in data if r["kind"]=="reservation"]
    release,=[r for r in data if r["kind"]=="release"]
    assert release["related_reference"]==hold["reference"] and release["net_microcredits"]=="0"
    assert request(ctx,"GET",BASE+"?category=refunds&after="+hold["reference"],auth)[0]==404
    refunds=page(ctx,auth,"refunds")
    assert refunds["next_cursor"] is None and len(refunds["data"])==7
    assert {v["refund"]["state"] for v in refunds["data"]}=={"succeeded","unknown","failed","cancelled"}
    for row in refunds["data"]:
        assert row["order_id"]==order and row["related_reference"]==purchase["reference"]
        assert row["refund"]["held_microcredits"]=="100" and row["refund"]["amount_minor"]=="50"
        expected=-100 if row["kind"]=="refund_end" and row["refund"]["state"]=="succeeded" else 0
        assert int(row["net_microcredits"])==expected
    assert page(ctx,auth)==first
    assert request(ctx,"DELETE",PAIR,auth)[0]==204
    assert request(ctx,"GET",BASE,auth)[0]==401
    assert request(ctx,"DELETE",A["BASE"]+"-pairing",legacy)[0]==204
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
    print("PASS wallet activity 29 transactions, tied timestamps, foreign cursor denied, 7 refund legs, exact integers, revocation")
    failed,=[r["reference"] for r in refunds["data"] if r["kind"]=="refund_end" and r["refund"]["state"]=="failed"]
    return dict(first=first["data"][0]["reference"],last=second["data"][-1]["reference"],failed=failed,order=order)


def stalled_read(ctx,sql,url,fixture,owner):
    auth=login(ctx,fixture)
    grant=str(uuid.UUID(auth["Authorization"].split(".")[1]))
    db=urlsplit(url)
    assert db.hostname=="127.0.0.1"
    penv=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port),PGUSER=unquote(db.username),
              PGPASSWORD=unquote(db.password or ""),PGDATABASE=db.path[1:])
    psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
    with subprocess.Popen([psql,"-X","-w","-qAt","-v","ON_ERROR_STOP=1"],env=penv,
                         stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as holder:
        try:
            holder.stdin.write(f"BEGIN; SELECT owner_id FROM wallets WHERE owner_id='{owner}' FOR UPDATE;\n")
            holder.stdin.flush()
            assert holder.stdout.readline().strip()==owner
            sql(f"UPDATE user_sessions SET idle_expires_at=floor(extract(epoch FROM clock_timestamp()))::bigint+4 "
                f"WHERE session_id=(SELECT session_id FROM personal_job_grants WHERE grant_id='{grant}')")
            with concurrent.futures.ThreadPoolExecutor(max_workers=1) as pool:
                result=pool.submit(request,ctx,"GET",BASE,auth)
                try:
                    deadline=time.monotonic()+3
                    while time.monotonic()<deadline:
                        if sql("SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND wait_event_type='Lock' AND query LIKE '%FROM wallets WHERE owner_id=%'")!="0":
                            break
                        time.sleep(.04)
                    else:
                        raise RuntimeError("Expected a real blocked wallet read")
                    sql(f"SELECT pg_sleep_until(to_timestamp(idle_expires_at)+interval '50 milliseconds') FROM user_sessions "
                        f"WHERE session_id=(SELECT session_id FROM personal_job_grants WHERE grant_id='{grant}')")
                finally:
                    holder.stdin.write("ROLLBACK;\n")
                    holder.stdin.flush()
                status,_,body=result.result(timeout=10)
                assert status==401 and b"balances" not in body and owner.encode() not in body
        finally:
            holder.stdin.close()
    assert request(ctx,"DELETE",PAIR,auth)[0]==204
    print("PASS real wallet lock wait and expiry before response, no leaked balance")


def main():
    if not __debug__:raise RuntimeError("Assertions required")
    cli=argparse.ArgumentParser()
    for name in ("environment","server-binary","prior","desktop"):
        cli.add_argument("--"+name,type=Path,required=True)
    cli.add_argument("--ingress",type=Path,default=ROOT/"distribution/personal/job-ingress.py")
    cli.add_argument("--bridge",type=Path)
    args=cli.parse_args()
    cfg=args.environment.resolve(strict=True)/"identity/user-config.json"
    profile=json.loads(cfg.read_bytes())
    assert (profile["issuer"],profile["user_origin"],profile["environment"])==(H["ISSUER"],H["SITE"],"dev")
    fixture=cfg.with_name("fixture.json")
    with tempfile.TemporaryDirectory(prefix="oa-wallet-") as tmp,database(args.environment/"database-url","orange_activity_") as (_,url):
        sql=H["database_client"](url)
        env=dict(PATH=os.defpath,ORANGE_ENV="development",DATABASE_URL=url,ORANGE_USER_CONFIG_FILE=str(cfg),ORANGE_USER_BIND="127.0.0.1:0")
        tls=Path(tmp)/"tls"
        subprocess.run([sys.executable,"-B",args.desktop/"scripts/prepare-personal-account-dev-tls.py","--output",tls],check=True)
        history="SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=132 AND success ORDER BY version"
        with listening(args.prior.resolve(strict=True),env,"User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations")=="132"
            legacy,_=A["connect"](api,fixture,"supply")
            code,_,raw=request(api,"GET",A["BASE"],legacy)
            assert code==200
            user,owner=[str(uuid.UUID(json.loads(raw)[f])) for f in ("user_id","owner_id")]
            before=sql(history)
            other,order,job=fixtures(sql,user,owner)
            ledger=snapshot(sql)
        with listening(args.server_binary.resolve(strict=True),env,"User API") as api,runpy.run_path(str(args.ingress))["running"](tls,urlsplit(api).port):
            assert sql(history)==before and sql("SELECT max(version) FROM _sqlx_migrations")=="133"
            ctx=ssl.create_default_context(cafile=str(tls/"ca.pem"))
            summary=exercise(ctx,sql,fixture,legacy,owner,user,other,order,job)
            if args.bridge:
                sys.path.insert(0,str(args.desktop.resolve(strict=True)/"scripts"))
                from wallet_activity_acceptance import qualify
                qualify(sql,lambda path:H["login"](ctx,path,fixture),tls,args.bridge,user,owner,summary)
                assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
            stalled_read(ctx,sql,url,fixture,owner)
            expired=login(ctx,fixture)
            sql(f"UPDATE users SET active=false WHERE user_id='{user}'; UPDATE users SET active=true WHERE user_id='{user}';")
            assert request(ctx,"GET",BASE,expired)[0]==401
            assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
            assert snapshot(sql)==ledger
            print("PASS upgrade 132 to 133: unchanged prior migrations, wallets, purchase lots and ledger entries")


if __name__=="__main__":
    try:main()
    except subprocess.CalledProcessError as exc:
        if exc.stderr:print(str(exc.stderr).splitlines()[0][:170],file=sys.stderr)
        raise
