"""An isolated local cluster with two independent sandbox settlement logins."""
from contextlib import contextmanager
import os
from pathlib import Path
import runpy
import secrets
import tempfile

from owned_postgres import database


@contextmanager
def voucher_database(prefix, environment):
    cluster_type = runpy.run_path(str(Path(__file__).with_name("check-index-clusters.py")))["Cluster"]
    tools = Path(os.environ.get("ORANGE_POSTGRES_BIN", "/opt/homebrew/opt/postgresql@17/bin"))
    with tempfile.TemporaryDirectory(prefix="oa-vouchers-", dir="/tmp") as scratch:
        cluster = cluster_type(tools, Path(scratch) / "db", "voucher")
        try:
            cluster.start()
            with database(cluster.folder / "database-url", prefix) as (name, url):
                password = secrets.token_hex(24)
                cluster.sql(name, f"CREATE ROLE oa_checker LOGIN PASSWORD '{password}'")
                cluster.sql(name, "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT, INSERT, UPDATE ON TABLES TO oa_checker")
                environment["ORANGE_VOUCHER_CHECKER_URL"] = (
                    f"postgresql://oa_checker:{password}@127.0.0.1:{cluster.port}/{name}"
                )
                yield name, url
        finally:
            environment.pop("ORANGE_VOUCHER_CHECKER_URL", None)
            cluster.stop()
