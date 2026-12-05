"""Exercise the observed-quote precondition during a rolling User API upgrade."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import uuid

from owner_route_http_fixture import request
from platform_package_smoke import listening


def verify(sql, root, dsn, old_api, new_api, migrate, writer, successor, config):
    history = "SELECT version,encode(checksum,'hex') FROM _sqlx_migrations WHERE success AND version<=110 ORDER BY version"
    versions = "SELECT max(version) FROM _sqlx_migrations WHERE success"
    original = sql(history)
    assert sql(versions) == "110" and len(original.splitlines()) == 110
    sql(f"""GRANT USAGE ON SCHEMA public TO {writer},{successor};
        GRANT SELECT,INSERT,UPDATE,DELETE ON ALL TABLES IN SCHEMA public TO {writer},{successor};
        GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA public TO {writer},{successor};""")
    token, csrf, session = secrets.token_hex(32), secrets.token_hex(32), str(uuid.uuid4())
    sql(f"""INSERT INTO user_sessions(token_hash,session_id,user_id,csrf_token,auth_time,idle_expires_at,absolute_expires_at)
        SELECT '{hashlib.sha256(token.encode()).hexdigest()}','{session}','author','{csrf}',t,t+900,t+1800
        FROM (SELECT floor(extract(epoch FROM now()))::bigint t) c""")
    headers = {"Cookie": "__Host-orange-user=" + token, "Origin": json.loads(config.read_bytes())["user_origin"],
               "X-CSRF-Token": csrf, "Content-Type": "application/json"}
    objects = root / "upgrade-objects"
    objects.mkdir(mode=0o700)
    env = dict(PATH=os.defpath, ORANGE_ENV="development", DATABASE_URL=dsn(writer),
               ORANGE_USER_CONFIG_FILE=str(config), ORANGE_USER_BIND="127.0.0.1:0",
               ORANGE_METRICS_BIND="127.0.0.1:0", ORANGE_ARTIFACT_ROOT=str(objects))
    route = "/api/v1/owners/buyer/write-authority"
    endpoint = "/api/v1/owners/buyer/market-text-quotes"
    budgets = "/api/v1/account/budgets"
    budget_request = {"scope_id": "rolling-upgrade", "limit": "10"}

    def call(service, path, status, body=None, key=None):
        hdr = headers if key is None else {**headers, "Idempotency-Key": key}
        code, meta, raw = request(service, path, "GET" if body is None else "POST", hdr, body)
        assert code == status, (path, status, code, raw[:160])
        if status == 404:
            return
        data = json.loads(raw)
        if path == endpoint:
            assert meta["cache-control"] == "no-store"
        return data

    counts = """SELECT (SELECT count(*) FROM quotes),(SELECT count(*) FROM jobs),
        (SELECT count(*) FROM ledger_entries),(SELECT count(*) FROM budget_roots WHERE owner_id='buyer'),
        gift,reserved_gift FROM wallets WHERE owner_id='buyer'"""
    with listening(old_api, env, "User API") as old:
        legacy = call(old, route, 200)
        assert legacy["state"] == "legacy"
        receipt = call(old, budgets, 200, budget_request, "rolling-budget")
        quote = dict(observed_authority=legacy, placement=dict(region_id="jp", model_version="reviewed", max_amount="10"),
                     request=dict(request_id="rolling-quote", root_budget_id=receipt["root_budget_id"], price_version="p",
                                  input_upload_id="input", input_version_id="input-v1", output_limit=1))
        call(old, endpoint, 404, quote, "rolling-quote")
        snapshot = sql(counts)
        assert snapshot == "0|0|0|1|15|0", snapshot
        migrate(new_api)
        migration = Path(__file__).resolve().parents[1] / "services/control-plane/migrations/0111_observed_market_authority.sql"
        checksum = hashlib.sha384(migration.read_bytes()).hexdigest()
        assert sql(versions) == "111" and sql(history) == original
        assert sql("SELECT encode(checksum,'hex') FROM _sqlx_migrations WHERE success AND version=111") == checksum
        with listening(new_api, env, "User API") as new:
            assert call(new, budgets, 200, budget_request, "rolling-budget") == receipt
            assert call(old, budgets, 200, budget_request, "rolling-budget") == receipt
            sql("SELECT orange_authority.hold('buyer',0,repeat('a',64))")
            assert call(old, route, 200)["state"] == "fenced"
            assert call(new, endpoint, 412, quote, "rolling-quote")["code"] == "OWNER_MARKET_AUTHORITY_CHANGED"
            call(old, endpoint, 404, quote, "rolling-quote")
            sql(f"SELECT orange_authority.activate('buyer',0,repeat('a',64),'us',1,'{successor}',repeat('b',64))")
            active = call(new, route, 200)
            assert active == call(old, route, 200) and active["authority_epoch"] == "1"
            stale = call(new, endpoint, 412, quote, "rolling-quote")
            assert (stale["code"], stale["retry_class"]) == ("OWNER_MARKET_AUTHORITY_CHANGED", "requote")
            bound = {**quote, "observed_authority": active}
            # The User API connection still uses the former writer login.
            call(new, endpoint, 503, bound, "rolling-quote")
            sql(f"UPDATE user_sessions SET revoked=true WHERE session_id='{session}'")
            call(new, endpoint, 401, quote, "rolling-quote")
            call(old, route, 401)
        migrate(new_api)
        assert sql(versions) == "111" and sql(history) == original and sql(counts) == snapshot
    return dict(previous_schema=110, current_schema=111, migration_sha384=checksum, prior_checksums_retained=110,
                same_budget_receipt_on_both_versions=True, overlapping_old_process=True, old_quote_http=404,
                stale_quote_http=412, old_writer_http=503, revoked_session_http=401, new_quotes=0, new_holds=0,
                repeat_migration_stable=True)
