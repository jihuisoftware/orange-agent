#!/usr/bin/env python3.12
"""Five disposable PostgreSQL instances. No shared development services or WAN."""
from contextlib import ExitStack
from pathlib import Path
import argparse
import json
import os
import re
import runpy
import secrets
import socket
import subprocess
import sys
import tempfile
import time

from local_test_model_memory import weight_slot
from platform_package_smoke import listening, request

ROOT = Path(__file__).resolve().parents[1]
REGIONS = ("us", "jp", "cn", "hk")


class Cluster:
    def __init__(self, tools, folder, name):
        folder.mkdir(mode=0o700)
        self.tools = tools
        self.folder = folder
        self.name = name
        self.user = "oa_" + name
        self.password = secrets.token_hex(24)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]
        self.url = f"postgresql://{self.user}:{self.password}@127.0.0.1:{self.port}/"
        (folder / "database-url").write_text(self.url + "postgres")
        pw = folder / "pw"
        pw.write_text(self.password + "\n")
        data = folder / "data"
        subprocess.run([tools / "initdb", "-D", data, "-U", self.user, "--locale=C",
                        "--encoding=UTF8", "--auth=scram-sha-256", "--pwfile", pw],
                       check=True, stdout=subprocess.DEVNULL)
        self.cmd = [tools / "pg_ctl", "-D", data, "-w"]
        self.running = False

    def start(self):
        opts = f"-h 127.0.0.1 -p {self.port} -k {self.folder} -c shared_buffers=16MB"
        subprocess.run([*self.cmd, "-l", self.folder / "db.log", "-o", opts, "start"],
                       check=True, stdout=subprocess.DEVNULL)
        self.running = True

    def stop(self):
        if self.running:
            subprocess.run([*self.cmd, "stop", "-m", "fast"], check=True, stdout=subprocess.DEVNULL)
            self.running = False

    def sql(self, db, query):
        return subprocess.check_output([self.tools / "psql", "-XwAt", "-v", "ON_ERROR_STOP=1", "-c", query],
            text=True, env=dict(PATH=os.defpath, PGHOST="127.0.0.1", PGPORT=str(self.port),
            PGUSER=self.user, PGPASSWORD=self.password, PGDATABASE=db, PGCONNECT_TIMEOUT="3")).strip()

    def create_index(self):
        db = f"orange_index_{self.name}_smoke"
        self.sql("postgres", f"CREATE DATABASE {db}")
        return dict(region=self.name, address="127.0.0.1", username=self.user,
                    password=self.password, port=self.port, database=db)

    def heartbeat(self, after="epoch"):
        db = f"orange_index_{self.name}_smoke"
        until = time.monotonic() + 14
        while time.monotonic() < until:
            if self.sql(db, "SELECT to_regclass('orange_index.cursor_state') IS NOT NULL") == "t":
                stamp = self.sql(db, "SELECT refreshed_at FROM orange_index.cursor_state "
                                 f"WHERE region='{self.name}' AND refreshed_at>'{after}'")
                if stamp:
                    return stamp
            time.sleep(.25)
        raise TimeoutError("No new heartbeat for " + self.name)


def expect_metrics(port, down=None, recovered=False):
    deadline = time.monotonic() + 10
    expected = {key: int(key != down) for key in REGIONS}
    while time.monotonic() < deadline:
        status, _, body = request(f"http://127.0.0.1:{port}", "/metrics")
        if status != 200:
            raise RuntimeError("Local metrics unavailable")
        values = {}
        for line in body.decode().splitlines():
            if not line.startswith("orange_personal_index_"):
                continue
            item = re.fullmatch(
                r'orange_personal_index_(ready|last_sync_seconds|remaining|failures_total|wait_timeouts_total|shared_reads_total|read_failures_total|pool_timeouts_total|read_deadlines_total)'
                r'\{region="(cn|hk|us|jp)"\} ([0-9.eE+-]+)', line)
            if not item:
                raise RuntimeError("Unexpected regional series or label")
            name, region, number = item.groups()
            values.setdefault(name, {})[region] = float(number)
        if (values.get("ready") == expected
                and all(values.get("remaining", {}).get(r) == 0 for r in REGIONS)
                and all(values.get("last_sync_seconds", {}).get(r, 0) > 0 for r in REGIONS)
                and ((down is None and not recovered) or values.get("failures_total", {}).get("hk", 0) >= 1)):
            return
        time.sleep(.2)
    raise TimeoutError("Regional metrics did not reflect the observed outage and recovery")


def exercise(root, args, writer, peers, config):
    model = json.loads((ROOT / "config/local-model.lock.json").read_bytes())["model"]
    if model["repository"] != "Qwen/Qwen2.5-0.5B-Instruct-GGUF":
        raise ValueError("The local test requires the approved 0.5B model")
    runtime = args.runtime.resolve(strict=True)
    weight = runtime / (model["sha256"] + ".gguf")
    meter = root / "meter"
    objects = root / "objects"
    meter.mkdir()
    objects.mkdir()
    counter = root / "counter.json"
    counter.write_text(json.dumps(dict(protocol=1, runtime_directory=str(meter),
        executable=str(runtime / "build/bin/llama-server"),
        executable_sha256=json.loads((runtime / "build.json").read_bytes())["executable_sha256"],
        model=str(weight), model_sha256=model["sha256"], model_bytes=model["bytes"],
        model_version="model-test", context_tokens=4096)))
    writer.sql("postgres", "CREATE DATABASE orange_fixture_dev")
    path = root / "peers.json"
    path.write_text(json.dumps([peer.create_index() for peer in peers.values()]))
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        metrics = sock.getsockname()[1]
    app = dict(PATH=os.defpath, DATABASE_URL=writer.url + "orange_fixture_dev", ORANGE_ENV="development",
               ORANGE_USER_BIND="127.0.0.1:0", ORANGE_USER_CONFIG_FILE=str(config),
               ORANGE_METER_CONFIG=str(counter), ORANGE_ARTIFACT_ROOT=str(objects),
               ORANGE_PERSONAL_INDEXES=str(path), ORANGE_METRICS_BIND=f"127.0.0.1:{metrics}")
    with weight_slot(weight, model), listening(args.binary.resolve(strict=True), app, "User API") as origin:
        before = {key: peer.heartbeat() for key, peer in peers.items()}
        expect_metrics(metrics)
        peers["hk"].stop()
        for key in ("us", "cn", "jp"):
            peers[key].heartbeat(before[key])
        if request(origin, "/api/v1/session")[0] != 401:
            raise RuntimeError("Lost identity protection during an index outage")
        expect_metrics(metrics, down="hk")
        peers["hk"].start()
        peers["hk"].heartbeat(before["hk"])
        expect_metrics(metrics, recovered=True)
    if json.loads((meter / "process.json").read_bytes())["phase"] != "stopped":
        raise RuntimeError("Counter exit not confirmed")
    print("PERSONAL_INDEX_SERVICE processes=5 hk=stopped,restarted other_heartbeats=3 auth=401 counter=stopped metrics=up,down,up labels=region", flush=True)


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("--pg-bin", type=Path, default=Path("/opt/homebrew/opt/postgresql@17/bin"))
    cli.add_argument("--binary", type=Path, help="Existing release API to test instead of building current sources")
    cli.add_argument("--runtime", type=Path, default=ROOT / ".local/model-runtime")
    cli.add_argument("--seconds", type=int, choices=range(361), default=0, metavar="0..360")
    args = cli.parse_args()
    # The service fault test precedes the Rust handler suite. Never silently
    # exercise a leftover executable from an older checkout.
    if args.binary is None:
        output = subprocess.check_output(
            ["cargo", "build", "--locked", "--offline", "-p", "orange-control-plane",
             "--bin", "orange-user-api", "--message-format=json-render-diagnostics"], cwd=ROOT)
        args.binary, = [Path(record["executable"]) for record in map(json.loads, output.splitlines())
                        if record.get("executable") and record["target"]["name"] == "orange-user-api"]
    discovery = runpy.run_path(str(ROOT / "scripts/check-personal-http-metrics.py"))["discovery"]
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="oari-", dir="/private/tmp" if sys.platform=="darwin" else "/tmp") as folder, ExitStack() as stack:
        root = Path(folder)
        def open_cluster(name):
            db = Cluster(args.pg_bin, root / name, name)
            db.start()
            stack.callback(db.stop)
            return db
        writer = open_cluster("writer")
        peers = {key: open_cluster(key) for key in REGIONS}
        issuer = stack.enter_context(discovery())
        (writer.folder / "identity").mkdir()
        config = writer.folder / "identity/user-config.json"
        config.write_text(json.dumps(dict(issuer=issuer, environment="dev", client_id="orange-user",
            client_secret=secrets.token_hex(32), required_acr="1", user_origin="https://127.0.0.1:8443")))
        (writer.folder / "model-runtime").symlink_to(args.runtime.resolve(strict=True), target_is_directory=True)
        exercise(root, args, writer, peers, config)
        subprocess.run([sys.executable, "-B", "scripts/check-personal-order.py", "--environment", writer.folder,
                        "--regions", "--regional-indexes", "--index-clusters", root, "--region-seconds", str(args.seconds)],
                       check=True, cwd=ROOT)


if __name__ == "__main__":
    main()
