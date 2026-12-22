#!/usr/bin/env python3.12
"""Check dedicated personal text approval through the local development TLS endpoint."""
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
BASE = "/api/v1/automation/text-order"
PAIR = BASE + "-pairing"


def exercise(ctx, fixture, sql, old):
    for legacy in old:
        assert request(ctx, "GET", BASE + "/budgets", legacy)[0] == 401
    grant = str(uuid.uuid4())
    token = f"ot1.{grant}." + secrets.token_hex(32)
    auth = {"Authorization": "Bearer " + token}
    path = "/api/v1/auth/desktop-text-order?" + urlencode(dict(grant=grant, verifier=H["digest"](token)))
    proof = H["login"](ctx, path, fixture)
    assert request(ctx, "GET", BASE + "/budgets", auth)[0] == 401
    body = dict(scope="text:order", proof=proof)
    assert request(ctx, "POST", PAIR, auth, dict(body, scope="jobs:read"))[0] == 422
    assert request(ctx, "POST", H["PAIR"], auth, body)[0] == 401
    status, _, data = request(ctx, "POST", PAIR, auth, body)
    assert status == 200 and json.loads(data)["scope"] == "text:order"
    assert request(ctx, "POST", PAIR, auth, body)[0] == 401
    status, _, data = request(ctx, "GET", BASE + "/budgets", auth)
    assert status == 200, status
    budgets = json.loads(data)
    assert budgets["user_id"] and budgets["owner_id"] and not budgets["data"]
    for extra in ({"Cookie": "session=unused"}, {"Origin": H["SITE"]}):
        assert request(ctx, "GET", BASE + "/budgets", auth | extra)[0] == 401
    assert request(ctx, "GET", A["BASE"], auth)[0] == 401
    assert request(ctx, "GET", BASE + "/orders/pending", auth)[0] == 404
    assert request(ctx, "POST", BASE + "/orders/pending", auth, {})[0] == 405
    assert request(ctx, "GET", BASE + "/submit", auth)[0] == 405
    assert request(ctx, "POST", BASE + "/budgets", auth, {})[0] == 405
    assert request(ctx, "POST", BASE + "/review", auth, {"prompt": "x" * 5000})[0] == 422
    assert request(ctx, "DELETE", PAIR, auth)[0] == 204
    assert request(ctx, "GET", BASE + "/budgets", auth)[0] == 401
    for legacy, target in zip(old, [H["PAIR"], A["BASE"] + "-pairing"], strict=True):
        assert request(ctx, "DELETE", target, legacy)[0] == 204
    for table in ("jobs", "personal_text_reviews", "personal_text_approvals", "artifacts"):
        assert sql("SELECT count(*) FROM " + table) == "0"
    assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked") == "0"
    print("PASS personal order OIDC over local HTTPS, purpose separation, single-use proof, method restrictions and revocation")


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
    with tempfile.TemporaryDirectory(prefix="orange-order-") as tmp, database(args.environment / "database-url", "orange_order_auth_") as (_, url):
        sql = H["database_client"](url)
        env = dict(PATH=os.defpath, ORANGE_ENV="development", DATABASE_URL=url, ORANGE_USER_CONFIG_FILE=str(cfg), ORANGE_USER_BIND="127.0.0.1:0")
        tls = Path(tmp) / "tls"
        subprocess.run([sys.executable, "-B", args.desktop / "scripts/prepare-personal-account-dev-tls.py", "--output", tls], check=True)
        history = "SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE version<=130 AND success ORDER BY version"
        with listening(args.prior.resolve(strict=True), env, "User API") as api:
            assert sql("SELECT max(version) FROM _sqlx_migrations") == "130"
            old = [A["connect"](api, fixture, role)[0] for role in ("job", "supply")]
            before = sql(history)
        objects = Path(tmp) / "objects"
        objects.mkdir(mode=0o700)
        env["ORANGE_ARTIFACT_ROOT"] = str(objects)
        with listening(args.server_binary.resolve(strict=True), env, "User API") as api, runpy.run_path(str(ROOT / "distribution/personal/job-ingress.py"))["running"](tls, urlsplit(api).port):
            assert sql(history) == before and sql("SELECT max(version) FROM _sqlx_migrations") == "131"
            exercise(ssl.create_default_context(cafile=str(tls / "ca.pem")), fixture, sql, old)
            print("PASS migration 130 to 131, prior checksums preserved, zero new artifacts or jobs")


if __name__ == "__main__":
    main()
