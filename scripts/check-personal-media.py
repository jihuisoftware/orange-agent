#!/usr/bin/env python3.12
"""Check dedicated personal attachment authorization through the local development TLS endpoint."""
import argparse
import hashlib
import http.client
import io
import struct
import wave
import zlib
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
from urllib.parse import urlencode, urlsplit

from owned_postgres import database
from platform_package_smoke import listening

ROOT = Path(__file__).resolve().parents[1]
A = runpy.run_path(str(ROOT / "scripts/check-personal-supply.py"))
H = A["H"]
request = H["request"]
BASE = "/api/v1/automation/media"
PAIR = BASE + "-pairing"


def samples():
    def chunk(tag,data):
        return struct.pack(">I",len(data))+tag+data+struct.pack(">I",zlib.crc32(tag+data))
    png=(b"\x89PNG\r\n\x1a\n"+chunk(b'IHDR',struct.pack(">IIBBBBB",2,1,8,2,0,0,0))+
         chunk(b'IDAT',zlib.compress(b'\0\x11\x22\x33\x44\x55\x66'))+chunk(b'IEND',b''))
    stream=io.BytesIO()
    with wave.open(stream,"wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(16000)
        w.writeframes(struct.pack("<hh",1234,-2345)*40000)
    return {"image/png":png,"audio/wav":stream.getvalue(),"text/plain":"个人文档 🍊\n".encode()}


def number():
    return str(uuid.uuid4())


def connect(ctx,fixture):
    grant=number()
    token=f"om1.{grant}."+secrets.token_hex(32)
    auth={"Authorization":"Bearer "+token}
    path="/api/v1/auth/desktop-media?"+urlencode(dict(grant=grant,verifier=H["digest"](token)))
    proof=H["login"](ctx,path,fixture)
    assert request(ctx,"GET",BASE,auth)[0]==401
    body=dict(scope="media:manage",proof=proof)
    assert request(ctx,"POST",PAIR,auth,dict(body,scope="text:order"))[0]==422
    assert request(ctx,"POST","/api/v1/automation/text-order-pairing",auth,body)[0]==401
    status,_,data=request(ctx,"POST",PAIR,auth,body)
    assert status==200 and json.loads(data)["scope"]=="media:manage" and json.loads(data)["grant_id"]==grant
    assert request(ctx,"POST",PAIR,auth,body)[0]==401
    return auth,grant


def foreign_grant(sql):
    owner,user,sid,gid=[number() for _ in range(4)]
    token="om1."+gid+"."+secrets.token_hex(32)
    digest=H["digest"](token)
    sql(f"""BEGIN;
        INSERT INTO owners(owner_id) VALUES('{owner}');
        INSERT INTO users(user_id,issuer,subject,personal_owner_id) VALUES('{user}','media-fixture','{user}','{owner}');
        INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
            VALUES('{secrets.token_hex(32)}','{sid}','{user}','{secrets.token_hex(32)}',0,
            floor(extract(epoch FROM clock_timestamp()))::bigint+3600,floor(extract(epoch FROM clock_timestamp()))::bigint+3600);
        INSERT INTO personal_job_pairings(pairing_id,session_id,user_id,owner_id,verifier,expires_unix,accepted,desktop_scope)
            VALUES('{gid}','{sid}','{user}','{owner}','{digest}',floor(extract(epoch FROM clock_timestamp()))::bigint+180,true,'media:manage');
        INSERT INTO personal_job_grants(grant_id,session_id,user_id,owner_id,verifier,created_unix,expires_unix,desktop_scope)
            SELECT pairing_id,session_id,user_id,owner_id,verifier,expires_unix-180,expires_unix+300,desktop_scope
            FROM personal_job_pairings WHERE pairing_id='{gid}';
        COMMIT;""")
    return {"Authorization":"Bearer "+token,"X-Orange-User":user,"X-Orange-Owner":owner}


def binary(ctx,method,path,headers,raw=None,interrupt=None):
    conn=http.client.HTTPSConnection("127.0.0.1",43122,context=ctx,timeout=15)
    try:
        if interrupt:
            conn.putrequest(method,path)
            for key,value in headers.items():
                conn.putheader(key,value)
            conn.putheader("Content-Length",str(len(raw)))
            conn.endheaders()
            # Pass the ingress read-ahead buffer before withholding the final
            # block. The upstream must have received a partial body.
            split=128*1024
            assert len(raw)>split
            conn.send(raw[:split])
            time.sleep(.2)
            interrupt()
            conn.send(raw[split:])
        else:
            conn.request(method,path,body=raw,headers=headers)
        r=conn.getresponse()
        data=r.read(2*1024*1024)
        assert r.headers.get('Cache-Control')=='no-store'
        return r.status,r.headers,data
    finally:
        conn.close()


def exercise(ctx,fixture,sql,old):
    for auth in old:
        assert request(ctx,"GET",BASE,auth)[0]==401
    auth,grant=connect(ctx,fixture)
    for extra in ({"Origin":H["SITE"]},{"Cookie":"irrelevant=x"}):
        assert request(ctx,"GET",BASE,auth|extra)[0]==401
    assert request(ctx,"GET","/api/v1/automation/text-order/budgets",auth)[0]==401
    code,_,body=request(ctx,"GET",BASE,auth)
    assert code==200,code
    page=json.loads(body)
    assert not page["data"] and page['next_cursor'] is None
    assert page['capabilities']['formats']==['image/png','audio/wav','text/plain']
    user,owner=[str(uuid.UUID(page[k])) for k in ('user_id','owner_id')]
    auth.update({"X-Orange-User":user,"X-Orange-Owner":owner})
    foreign=foreign_grant(sql)
    def send(uid,kind,raw,extra=None,interrupt=None):
        headers=auth|{"Content-Type":kind,"X-Orange-Media-Consent":"upload_personal_attachment_v1",
            "Idempotency-Key":uid,"X-Orange-Sha256":hashlib.sha256(raw).hexdigest()}|(extra or {})
        return binary(ctx,"PUT",BASE+"/uploads/"+uid,headers,raw,interrupt)
    fixtures=samples()
    uid=number()
    for kind,raw in [('audio/wav',fixtures['image/png']),('image/png',fixtures['audio/wav']),
                     ('image/png',fixtures['image/png']+b'bad'),('audio/wav',fixtures['audio/wav'][:-1]),
                     ('text/plain',b'\xff'),('text/plain',b'abc\0d')]:
        assert send(uid,kind,raw)[0]==422,kind
    for _ in range(5):
        status,_,_=send(uid,'text/plain',b'X'*65537)
        assert status==413, ('oversize UTF-8',status)
    print('PASS five consecutive oversized TXT submissions rejected with HTTP 413',flush=True)
    for key,bad,status in [('X-Orange-Media-Consent','skip',422),('X-Orange-User',number(),403),
        ('X-Orange-Owner',number(),403),('Idempotency-Key',number(),422),('X-Orange-Sha256','0'*64,422)]:
        assert send(uid,'text/plain',b'test',{key:bad})[0]==status,key
    assert sql("SELECT count(*) FROM artifacts")=="0"
    print("PASS unsupported media, corrupt containers, oversize text, identity, digest and consent before effects",flush=True)
    stored=[]
    for kind,raw in fixtures.items():
        if kind=='text/plain':
            raw=raw.ljust(65536,b'X')
        uid=number()
        code,_,body=send(uid,kind,raw)
        assert code==200,(kind,code)
        row=json.loads(body)
        assert row["owner_id"]==owner and row['upload_id']==uid and row['state']=='available'
        assert row['size_bytes']==str(len(raw)) and row['media_type']==kind
        assert row['sha256']==hashlib.sha256(raw).hexdigest()
        assert json.loads(send(uid,kind,raw)[2])==row
        assert send(uid,"text/plain",b'changed')[0]==409
        path=BASE+"/uploads/"+uid
        version=path+"/"+row['version_id']
        status,headers,data=binary(ctx,'GET',version,auth)
        assert status==200 and data==raw and headers.get("Content-Disposition")=="attachment"
        assert headers.get("ETag")=='"'+row["sha256"]+'"'
        assert binary(ctx,'GET',version,foreign)[0]==404
        assert request(ctx,'GET',path,foreign)[0]==404
        assert request(ctx,'GET',BASE+'?after='+uid,foreign)[0]==404
        assert request(ctx,'GET',path,auth)[0]==200
        assert binary(ctx,'GET',path+"/"+number(),auth)[0]!=200
        stored.append(row)
    assert sql("SELECT count(*) FROM artifacts")=="3"
    page=json.loads(request(ctx,"GET",BASE,auth)[2])
    assert [r["file"] for r in page["data"]]==list(reversed(stored))
    assert all(int(r["retention"]["due_unix"])-int(r["retention"]["anchor_unix"])==86400 for r in page["data"])
    assert len(json.loads(request(ctx,'GET',BASE+'?after='+stored[-1]["upload_id"],auth)[2])['data'])==2
    print("PASS PNG WAV UTF8 round trips, duplicate PUT, original version, different user and scoped cursor",flush=True)
    # A normal upload owned by the same person is not a media-panel
    # attachment. Its identifier must not become a general access capability.
    hidden,other_artifact,other_version=number(),number(),number()
    sql(f"""BEGIN;
        INSERT INTO artifacts(artifact_id,version_id,root_id,owner_id,creator_id,sha256,size_bytes,media_type)
        SELECT '{other_artifact}','{other_version}',root_id,owner_id,creator_id,sha256,size_bytes,media_type
        FROM artifacts WHERE artifact_id='{stored[0]["artifact_id"]}';
        INSERT INTO artifact_uploads(owner_id,upload_id,artifact_id,request_digest)
        SELECT owner_id,'{hidden}','{other_artifact}',request_digest FROM artifact_uploads WHERE artifact_id='{stored[0]["artifact_id"]}';
        UPDATE artifact_capacity SET records=records+1;
        COMMIT;""")
    hidden_path=BASE+"/uploads/"+hidden
    assert request(ctx,'GET',hidden_path,auth)[0]==404
    assert binary(ctx,'GET',hidden_path+'/'+other_version,auth)[0]==404
    assert binary(ctx,'DELETE',hidden_path+'/'+other_version,auth|{"Idempotency-Key":hidden,"X-Orange-Media-Consent":"delete_personal_attachment_v1"})[0]==404
    assert send(hidden,"image/png",fixtures["image/png"])[0]==404
    assert sql(f"SELECT state FROM artifacts WHERE artifact_id='{other_artifact}'")=="staging"
    for i in range(15):
        assert send(number(),"text/plain",f"page {i}".encode())[0]==200
    one=json.loads(request(ctx,'GET',BASE,auth)[2])
    assert len(one["data"])==16 and one["next_cursor"]==one["data"][-1]["file"]["upload_id"]
    two=json.loads(request(ctx,'GET',BASE+'?after='+one["next_cursor"],auth)[2])
    ids={item["file"]["upload_id"] for item in one["data"]+two["data"]}
    assert len(two['data'])==2 and two['next_cursor'] is None and len(ids)==18 and hidden not in ids
    print("PASS 16+2 attachment pagination and exclusion of same-user ordinary uploads",flush=True)
    row=stored[0]
    uid=row['upload_id']
    version=BASE+"/uploads/"+uid+"/"+row['version_id']
    delete={"Idempotency-Key":uid,"X-Orange-Media-Consent":"delete_personal_attachment_v1"}
    assert binary(ctx,"DELETE",version,foreign|delete)[0]==404
    assert binary(ctx,"DELETE",version,auth)[0]==422
    assert binary(ctx,"DELETE",BASE+"/uploads/"+uid+"/"+number(),auth|delete)[0]==409
    sql(f"INSERT INTO artifact_pins(artifact_id,reference_id) VALUES('{row['artifact_id']}','media-active-fixture')")
    assert binary(ctx,"DELETE",version,auth|delete)[0]==409
    sql(f"DELETE FROM artifact_pins WHERE artifact_id='{row['artifact_id']}' AND reference_id='media-active-fixture'")
    for _ in range(2):
        status,_,data=binary(ctx,"DELETE",version,auth|delete)
        assert status==200 and json.loads(data)["state"]=="deleted"
    assert binary(ctx,'GET',version,auth)[0]==410
    assert send(uid,'image/png',fixtures['image/png'])[0]==410
    expired=stored[1]
    sql(f"UPDATE artifact_retention_clocks SET anchor_at=clock_timestamp()-interval '25 hours' WHERE artifact_id='{expired['artifact_id']}'")
    assert binary(ctx,"GET",BASE+"/uploads/"+expired["upload_id"]+"/"+expired['version_id'],auth)[0]==410
    print("PASS active-reference deletion fence, immutable tombstone and elapsed retention denial",flush=True)
    late=number()
    code,_,_=send(late,'audio/wav',fixtures['audio/wav'],interrupt=lambda:sql(f"UPDATE personal_job_grants SET revoked=true WHERE grant_id='{grant}'"))
    assert code in (401,403),code
    assert sql(f"SELECT count(*) FROM artifact_uploads WHERE upload_id='{late}'")=='0'
    assert request(ctx,'GET',BASE,auth)[0]==401
    for legacy,target in zip(old,[H["PAIR"],A["BASE"]+"-pairing"],strict=True):
        assert request(ctx,"DELETE",target,legacy)[0]==204
    assert request(ctx,"DELETE",PAIR,foreign)[0]==204
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
    assert sql("SELECT count(*) FROM jobs")=="0"
    print("PASS in-flight transfer revocation, no new object, no job and no remaining grant",flush=True)


def main():
    if not __debug__:
        raise RuntimeError("Assertions required")
    parser = argparse.ArgumentParser()
    for opt in ("environment", "server-binary", "prior", "desktop"):
        parser.add_argument("--" + opt, type=Path, required=True)
    args = parser.parse_args()
    cfg = args.environment.resolve(strict=True) / "identity/user-config.json"
    identity = json.loads(cfg.read_bytes())
    assert (identity["issuer"], identity["client_id"], identity["user_origin"], identity["environment"]) == (H["ISSUER"], "orange-user", H["SITE"], "dev")
    fixture = cfg.with_name("fixture.json")
    with tempfile.TemporaryDirectory(prefix="orange-media-") as tmp, database(args.environment / "database-url", "orange_media_auth_") as (_, url):
        sql = H["database_client"](url)
        env = dict(PATH=os.defpath, ORANGE_ENV="development", DATABASE_URL=url, ORANGE_USER_CONFIG_FILE=str(cfg), ORANGE_USER_BIND="127.0.0.1:0")
        tls = Path(tmp) / "tls"
        subprocess.run([sys.executable, "-B", args.desktop / "scripts/prepare-personal-account-dev-tls.py", "--output", tls], check=True)
        history = "SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=136 AND success ORDER BY version"
        with listening(args.prior.resolve(strict=True), env, "User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations") == "136"
            old = [A["connect"](api, fixture, role)[0] for role in ("job", "supply")]
            before = sql(history)
        objects = Path(tmp) / "objects"
        objects.mkdir(mode=0o700)
        env["ORANGE_ARTIFACT_ROOT"] = str(objects)
        with listening(args.server_binary.resolve(strict=True), env, "User API") as api, runpy.run_path(str(ROOT / "distribution/personal/job-ingress.py"))["running"](tls, urlsplit(api).port):
            assert sql(history) == before and sql("SELECT max(version) FROM _sqlx_migrations") == "147"
            exercise(ssl.create_default_context(cafile=str(tls / "ca.pem")), fixture, sql, old)
            print("PASS migration 136 to 147, prior checksums preserved, private objects only, no orders or payments")


if __name__ == "__main__":
    main()
