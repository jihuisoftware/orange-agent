#!/usr/bin/env python3
"""Check the schema-mode contract of the source or extracted distribution launcher."""
import argparse
import copy
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile


def verify(package):
    tool = package / "platform-role.py"
    plan = runpy.run_path(str(tool))["plan"]
    original = json.loads((package / "config/development-roles.example.json").read_bytes())
    with tempfile.TemporaryDirectory() as directory:
        config = Path(directory) / "roles.json"

        def evaluate(doc):
            config.write_text(json.dumps(doc))
            return plan(config)[0]

        def rejected(doc):
            try:
                evaluate(doc)
            except ValueError:
                return
            raise AssertionError("Invalid schema configuration accepted")

        baseline = evaluate(original)
        assert all("ORANGE_SERVICE_SCHEMA_MODE" not in env for env, _ in baseline.values())
        selected = copy.deepcopy(original)
        selected["roles"]["user-api"]["schema_mode"] = "verify"
        selected["roles"]["cloud-host-gateway"]["schema_mode"] = "apply"
        configs = evaluate(selected)
        assert configs["user-api"][0]["ORANGE_SERVICE_SCHEMA_MODE"] == "verify"
        assert configs["cloud-host-gateway"][0]["ORANGE_SERVICE_SCHEMA_MODE"] == "apply"
        assert "worker-gateway" not in configs
        subprocess.run([sys.executable, "-I", tool, "describe", config], check=True, stdout=subprocess.DEVNULL)
        standalone = copy.deepcopy(selected)
        worker = standalone["roles"]["worker-gateway"]
        worker.update(placement="standalone", database_url_file="worker-db", schema_mode="verify")
        assert evaluate(standalone)["worker-gateway"][0]["ORANGE_SERVICE_SCHEMA_MODE"] == "verify"
        for unsupported in ("worker", "cloud-host-node", "admin-api", "worker-gateway"):
            bad = copy.deepcopy(selected)
            bad["roles"].setdefault(unsupported, {"config_file": "node.json"})["schema_mode"] = "verify"
            rejected(bad)
        for invalid in ("Verify", "", None, True, {}):
            selected["roles"]["user-api"]["schema_mode"] = invalid
            rejected(selected)
    print("PASS deployment schema modes, co-host inheritance, invalid and unsupported role settings")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--package", type=Path, default=Path(__file__).resolve().parents[1] / "distribution/platform")
    verify(parser.parse_args().package)
