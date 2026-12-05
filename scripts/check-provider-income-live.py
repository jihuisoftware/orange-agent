#!/usr/bin/env python3.12
"""Drive the Flutter provider panel against reciprocal settled 0.5B jobs in the caller's private database."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
from urllib.parse import unquote, urlsplit
import uuid

from environment import APP, ROOT, tool_environment

account=runpy.run_path(str(ROOT/"scripts/check-personal-account-live.py"))


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    for arg in ("database-url-file","server-repo","environment","bridge","server-binary"):
        parser.add_argument("--"+arg,type=Path,required=True)
    a=parser.parse_args()
    db=urlsplit(a.database_url_file.read_text().strip())
    name=db.path.lstrip("/")
    if db.hostname not in ("127.0.0.1","localhost","::1") or not re.fullmatch(r"orange_text_journeys_[0-9a-f]{32}",name):
        raise ValueError("Private text journey database required")
    penv=dict(os.environ,PGHOST=db.hostname,PGPORT=str(db.port or 5432),PGUSER=unquote(db.username or ""),
              PGPASSWORD=unquote(db.password or ""),PGDATABASE=name)
    psql=shutil.which("psql") or "/opt/homebrew/opt/postgresql@17/bin/psql"
    def sql(statement,**variables):
        args=[psql,"-XqwAt","-v","ON_ERROR_STOP=1"]
        for k,v in variables.items():args+=["-v",k+"="+v]
        return subprocess.check_output(args,input=statement,text=True,env=penv).strip()

    rows=sql("""SELECT json_build_object('user',u.user_id,'owner',s.provider_owner_id,'job',s.job_id,'units',s.provider_pending::text)
        FROM job_settlements s JOIN users u ON u.personal_owner_id=s.provider_owner_id
        WHERE s.provider_pending>0 ORDER BY s.provider_owner_id,s.job_id;""")
    result=[json.loads(line) for line in rows.splitlines()]
    assert len(result)==2 and result[0]["owner"]!=result[1]["owner"]
    own,other=result
    private=a.environment.resolve(strict=True)
    cfg=private/"identity/user-config.json"
    site=json.loads(cfg.read_bytes())["user_origin"]
    assert site=="https://127.0.0.1:43122"
    sys.path.insert(0,str(a.server_repo.resolve(strict=True)/"scripts"))
    from acceptance_origins import reserve_origins
    from platform_package_smoke import listening
    reserve_origins(43122)
    env,tools=tool_environment()
    # The caller's Cargo target may belong to a different Rust version and workspace.
    env["CARGO_TARGET_DIR"]=str(ROOT/".local/provider-income-bridge")
    env["CARGO_NET_OFFLINE"]="true"
    subprocess.run([tools["flutter"],"--suppress-analytics","pub","get","--offline","--enforce-lockfile"],cwd=APP,env=env,check=True)
    cookie,csrf=secrets.token_hex(32),secrets.token_hex(32)
    sql("""INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        SELECT :'digest',:'sid',:'uid',:'csrf',t,t+900,t+1800 FROM (SELECT floor(extract(epoch FROM now()))::bigint t)x;""",
        digest=hashlib.sha256(cookie.encode()).hexdigest(),sid=str(uuid.uuid4()),uid=own["user"],csrf=csrf)
    kid=str(uuid.uuid4())
    value=f"oe1.{kid}.{secrets.token_hex(32)}"
    hdr={"Cookie":"__Host-orange-user="+cookie,"Origin":site,"X-CSRF-Token":csrf,"Idempotency-Key":kid,"Content-Type":"application/json"}
    server=dict(PATH=os.defpath,ORANGE_ENV="development",ORANGE_USER_CONFIG_FILE=str(cfg),
                ORANGE_DATABASE_URL_FILE=str(a.database_url_file.resolve(strict=True)),ORANGE_SERVICE_SCHEMA_MODE="verify",
                ORANGE_USER_BIND="127.0.0.1:0",ORANGE_METRICS_BIND="127.0.0.1:0")
    with tempfile.TemporaryDirectory() as directory:
        tmp=Path(directory).resolve()
        (tmp/"host").mkdir(mode=0o700)
        subprocess.run([sys.executable,ROOT/"scripts/prepare-personal-account-dev-tls.py","--output",tmp/"tls"],check=True)
        shutil.copyfile(tmp/"tls/ca.pem",tmp/"ca.pem")
        with listening(a.server_binary.resolve(strict=True),server,"User API") as origin,account["proxy"](origin,tmp/"tls") as counts:
            path="/api/v1/account/earnings-keys/"+kid
            status,_,_=account["api_request"](origin,path,"PUT",hdr,json.dumps(dict(scope="earnings:read",audience="orange-provider-income-v1",
                            label="desktop earnings fixture",ttl_seconds=900,verifier=hashlib.sha256(value.encode()).hexdigest())))
            assert status==200
            handoff=tmp/"income.json"
            handoff.touch(mode=0o600)
            handoff.write_text(json.dumps(dict(own=own,foreign_job=other["job"],credential=value)))
            runenv=dict(env,ORANGE_TEST_ACCOUNT_DIRECTORY=str(tmp),ORANGE_TEST_ACCOUNT_LIBRARY=str(a.bridge.resolve(strict=True)))
            with tempfile.TemporaryFile() as out:
                child=subprocess.Popen([tools["flutter"],"--suppress-analytics","test","--no-pub","--reporter","expanded",
                        "acceptance/provider_income_test.dart"],cwd=APP,env=runenv,stdout=out,stderr=subprocess.STDOUT)
                revoked=False
                try:
                    deadline=time.monotonic()+300
                    while child.poll() is None:
                        if not revoked and (tmp/"income-shown").exists():
                            assert account["api_request"](origin,path,"DELETE",hdr)[0]==204
                            revoked=True
                        if time.monotonic()>deadline:raise TimeoutError("Flutter income acceptance deadline")
                        time.sleep(.1)
                    out.seek(0)
                    log=out.read().decode(errors="replace").replace(value,"[redacted]")
                    print(log,flush=True)
                    assert child.returncode==0 and "All tests passed!" in log and revoked and counts["earnings"]>=3
                finally:
                    if child.poll() is None:child.terminate();child.wait(timeout=15)
                    if not revoked:account["api_request"](origin,path,"DELETE",hdr)
    print(json.dumps(dict(provider_income_surface="flutter",actual_settled_jobs=len(result),displayed_units=own["units"],
                          verified_origin=site,other_cursor_refused=True,revoked_view_cleared=True)),flush=True)


if __name__=="__main__":main()
