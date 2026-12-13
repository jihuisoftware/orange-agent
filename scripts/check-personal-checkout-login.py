#!/usr/bin/env python3.12
"""Check dedicated personal sandbox checkout through the local development TLS endpoint."""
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
BASE = "/api/v1/automation/test-checkout"
PAIR = BASE + "-pairing"


def exercise(ctx, fixture, sql, old):
    grant = str(uuid.uuid4())
    token = f"op1.{grant}." + secrets.token_hex(32)
    auth = {"Authorization": "Bearer " + token}
    path = "/api/v1/auth/desktop-test-checkout?" + urlencode(dict(grant=grant, verifier=H["digest"](token)))
    proof = H["login"](ctx, path, fixture)
    body = dict(scope="checkout:test", proof=proof)
    assert request(ctx, "POST", PAIR, auth, dict(body, scope="text:order"))[0] == 422
    assert request(ctx, "POST", "/api/v1/automation/text-order-pairing", auth, body)[0] == 401
    assert request(ctx, "POST", PAIR, old[0], body)[0] == 401
    status, _, data = request(ctx, "POST", PAIR, auth, body)
    assert status == 200 and json.loads(data)["scope"] == "checkout:test"
    assert request(ctx, "POST", PAIR, auth, body)[0] == 401
    assert request(ctx, "GET", H["WHO"], auth)[0] == 401
    assert request(ctx, "GET", A["BASE"], auth)[0] == 401
    assert request(ctx, "GET", H["WHO"], old[0])[0] == 200
    assert request(ctx, "GET", A["BASE"], old[1])[0] == 200
    assert request(ctx, "GET", BASE + "/catalog", auth)[0] == 404
    assert request(ctx, "POST", BASE + "/orders", auth, {})[0] == 404
    assert request(ctx, "GET", BASE + "/orders", auth)[0] == 405
    assert request(ctx, "POST", BASE + "/return", auth, {})[0] == 405
    assert request(ctx, "DELETE", PAIR, auth)[0] == 204
    for legacy, target in zip(old, [H["PAIR"], A["BASE"] + "-pairing"], strict=True):
        assert request(ctx, "DELETE", target, legacy)[0] == 204
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked") == "0"
    assert sql("SELECT count(*) FROM test_checkout_orders") == "0"
    assert sql("SELECT count(*) FROM ledger_transactions") == "0"
    print("PASS scoped checkout login, proof replay denied, prior grants unchanged and no provider means no order")


def main():
    if not __debug__:
        raise RuntimeError("Assertions required")
    parser = argparse.ArgumentParser()
    for opt in ("environment", "server-binary", "prior", "desktop"):
        parser.add_argument("--" + opt, type=Path, required=True)
    parser.add_argument("--ingress",type=Path,default=ROOT/"distribution/personal/job-ingress.py")
    args = parser.parse_args()
    cfg = args.environment.resolve(strict=True) / "identity/user-config.json"
    identity = json.loads(cfg.read_bytes())
    assert (identity["issuer"], identity["client_id"], identity["user_origin"], identity["environment"]) == (H["ISSUER"], "orange-user", H["SITE"], "dev")
    fixture = cfg.with_name("fixture.json")
    with tempfile.TemporaryDirectory(prefix="orange-pay-") as tmp, database(args.environment / "database-url", "orange_pay_auth_") as (_, url):
        sql = H["database_client"](url)
        env = dict(PATH=os.defpath, ORANGE_ENV="development", DATABASE_URL=url, ORANGE_USER_CONFIG_FILE=str(cfg), ORANGE_USER_BIND="127.0.0.1:0")
        tls = Path(tmp) / "tls"
        subprocess.run([sys.executable, "-B", args.desktop / "scripts/prepare-personal-account-dev-tls.py", "--output", tls], check=True)
        history = "SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=131 AND success ORDER BY version"
        with listening(args.prior.resolve(strict=True), env, "User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations") == "131"
            old = [A["connect"](api, fixture, role)[0] for role in ("job", "supply")]
            before = sql(history)
        objects = Path(tmp) / "objects"
        objects.mkdir(mode=0o700)
        env["ORANGE_ARTIFACT_ROOT"] = str(objects)
        with listening(args.server_binary.resolve(strict=True), env, "User API") as api, runpy.run_path(str(args.ingress))["running"](tls, urlsplit(api).port):
            assert sql(history) == before and sql("SELECT max(version) FROM _sqlx_migrations") == "132"
            exercise(ssl.create_default_context(cafile=str(tls / "ca.pem")), fixture, sql, old)
            print("PASS migration 131 to 132, prior checksums preserved, no ledger entries")


if __name__ == "__main__":
    main()
