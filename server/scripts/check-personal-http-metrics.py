#!/usr/bin/env python3.12
"""Run the personal listener and real migrations on a disposable, socket-only cluster."""
import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import runpy
import secrets
import tempfile
import threading
from urllib.parse import urlencode

from http_metrics_smoke import exercise, ROOT


@contextmanager
def discovery():
    # Only the startup metadata is served. This does not test login or issue tokens.
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_GET(self):
            if self.path == "/.well-known/openid-configuration":
                response = dict(issuer=issuer, authorization_endpoint=issuer + "/authorize",
                                token_endpoint=issuer + "/token", jwks_uri=issuer + "/keys",
                                response_types_supported=["code"], subject_types_supported=["public"],
                                id_token_signing_alg_values_supported=["RS256"])
            elif self.path == "/keys":
                response = {"keys": []}
            else:
                self.send_error(404)
                return
            body = json.dumps(response).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        issuer = f"http://127.0.0.1:{server.server_port}"
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            yield issuer
        finally:
            server.shutdown()
            worker.join(timeout=5)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", type=Path, required=True)
    binary = parser.parse_args().binary.resolve(strict=True)
    if binary.name != "orange-user-api":
        parser.error("Only the user-facing API is supported")
    cluster = runpy.run_path(str(ROOT / "scripts/check-development-database-boundary.py"))["cluster"]
    with tempfile.TemporaryDirectory(prefix="oa-metrics-", dir="/private/tmp") as folder:
        tmp = Path(folder)
        with discovery() as issuer, cluster(tmp) as (sock, sql):
            sql("CREATE DATABASE orange_fixture_dev")
            config = tmp / "user.json"
            config.write_text(json.dumps(dict(issuer=issuer, environment="dev", client_id="orange-user",
                                              client_secret=secrets.token_hex(32), required_acr="1",
                                              user_origin="https://127.0.0.1:8443")))
            config.chmod(0o600)
            env = dict(PATH=os.defpath, ORANGE_ENV="development", ORANGE_USER_BIND="127.0.0.1:0",
                       ORANGE_METRICS_BIND="127.0.0.1:0", ORANGE_USER_CONFIG_FILE=str(config),
                       DATABASE_URL="postgresql://orange_fixture@localhost/orange_fixture_dev?"
                       + urlencode({"host": str(sock)}))
            log = tmp / "user.log"
            try:
                exercise(binary, "user", "Development User API", env, log)
            except RuntimeError:
                if log.exists():
                    for line in log.read_text().splitlines():
                        try:
                            err = json.loads(line)
                        except ValueError:
                            continue
                        if isinstance(err, dict) and err.get("event") == "startup_failed":
                            print("Startup failed", err.get("code"), err.get("field"))
                raise
            version = sql("SELECT MAX(version) FROM _sqlx_migrations WHERE success", "orange_fixture_dev")
            expected = max(int(p.name.split("_")[0]) for p in
                           (ROOT.parent / "services/control-plane/migrations").glob("[0-9]*_*.sql"))
            if int(version) != expected:
                raise RuntimeError("The personal API did not migrate the empty database")
            print("PASS PostgreSQL schema", version, "OIDC discovery fixture only; no login attempted")


if __name__ == "__main__":
    main()
