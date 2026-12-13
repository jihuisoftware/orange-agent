#!/usr/bin/env python3.12
"""Check dedicated personal text streaming authorization through the local development TLS endpoint."""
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
from platform_package_smoke import listening

ROOT = Path(__file__).resolve().parents[1]
A = runpy.run_path(str(ROOT / "scripts/check-personal-supply.py"))
H = A["H"]
request = H["request"]
BASE = "/api/v1/automation/text-stream"
PAIR = BASE + "-pairing"


def exercise(ctx, fixture, sql, old):
    route=BASE+"/orders/unavailable/jobs/unavailable"
    for legacy in old:
        assert request(ctx,"GET",route,legacy)[0]==401
    grant=str(uuid.uuid4())
    token=f"of1.{grant}."+secrets.token_hex(32)
    auth={"Authorization":"Bearer "+token}
    path="/api/v1/auth/desktop-text-stream?"+urlencode(dict(grant=grant,verifier=H["digest"](token)))
    proof=H["login"](ctx,path,fixture)
    assert request(ctx,"GET",route,auth)[0]==401
    body=dict(scope="text:stream",proof=proof)
    assert request(ctx,"POST",PAIR,auth,dict(body,scope="text:order"))[0]==422
    assert request(ctx,"POST","/api/v1/automation/text-order-pairing",auth,body)[0]==401
    status,_,data=request(ctx,"POST",PAIR,auth,body)
    assert status==200 and json.loads(data)["scope"]=="text:stream" and json.loads(data)["grant_id"]==grant
    assert request(ctx,"POST",PAIR,auth,body)[0]==401
    assert request(ctx,"GET",route,auth)[0]==422
    watch=auth|{"X-Orange-Connection-Generation":str(uuid.uuid4())}
    assert request(ctx,"GET",route,watch)[0]==404
    assert request(ctx,"GET",route+"/committed",auth)[0]==404
    assert request(ctx,"POST",route,auth,{})[0]==405
    assert request(ctx,"GET",route+"/cancel",auth)[0]==404
    assert request(ctx,"POST",route+"/committed",auth,{})[0]==405
    assert request(ctx,"GET","/api/v1/automation/text-result/orders/unavailable/jobs/unavailable",auth)[0]==401
    for extra in ({"Cookie":"session=unused"},{"Origin":H["SITE"]}):
        assert request(ctx,"GET",route,auth|extra)[0]==401
    for other in ("text-order/budgets","supply","wallet-activity"):
        assert request(ctx,"GET","/api/v1/automation/"+other,auth)[0]==401
    assert request(ctx,"DELETE",PAIR,auth)[0]==204
    assert request(ctx,"GET",route,auth)[0]==401
    for legacy,target in zip(old,[H["PAIR"],A["BASE"]+"-pairing"],strict=True):
        assert request(ctx,"DELETE",target,legacy)[0]==204
    for table in ("jobs","personal_text_reviews","personal_text_approvals","artifacts"):
        assert sql("SELECT count(*) FROM "+table)=="0"
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=="0"
    print("PASS real text:stream proof, replay denial, per-scope isolation, logout and method filter")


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
    with tempfile.TemporaryDirectory(prefix="orange-stream-") as tmp, database(args.environment / "database-url", "orange_stream_auth_") as (_, url):
        sql = H["database_client"](url)
        env = dict(PATH=os.defpath, ORANGE_ENV="development", DATABASE_URL=url, ORANGE_USER_CONFIG_FILE=str(cfg), ORANGE_USER_BIND="127.0.0.1:0")
        tls = Path(tmp) / "tls"
        subprocess.run([sys.executable, "-B", args.desktop / "scripts/prepare-personal-account-dev-tls.py", "--output", tls], check=True)
        history = "SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=135 AND success ORDER BY version"
        with listening(args.prior.resolve(strict=True), env, "User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations") == "135"
            old = [A["connect"](api, fixture, role)[0] for role in ("job", "supply")]
            before = sql(history)
        objects = Path(tmp) / "objects"
        objects.mkdir(mode=0o700)
        env["ORANGE_ARTIFACT_ROOT"] = str(objects)
        with listening(args.server_binary.resolve(strict=True), env, "User API") as api, runpy.run_path(str(ROOT / "distribution/personal/job-ingress.py"))["running"](tls, urlsplit(api).port):
            assert sql(history) == before and sql("SELECT max(version) FROM _sqlx_migrations") == "136"
            exercise(ssl.create_default_context(cafile=str(tls / "ca.pem")), fixture, sql, old)
            print("PASS migration 135 to 136, prior checksums preserved, zero new artifacts or jobs")


if __name__ == "__main__":
    main()
