"""Run all Admin action cases with independent PostgreSQL clocks, locks and price schedulers."""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import re
import subprocess

from owned_postgres import database_at


def run_cases(cargo, root, environment):
    command = [cargo, "test", "-p", "orange-control-plane", "--features", "admin-action-schedule-tests",
               "--test", "admin_actions", "--locked", "--offline", "--no-run", "--message-format=json"]
    artifacts = []
    with subprocess.Popen(command, cwd=root, env=environment, stdout=subprocess.PIPE, text=True) as build:
        for line in build.stdout:
            item = json.loads(line)
            if item.get("reason") == "compiler-message" and item["message"].get("rendered"):
                print(item["message"]["rendered"], end="", flush=True)
            if (item.get("reason") == "compiler-artifact" and item["target"]["name"] == "admin_actions"
                    and item["target"]["kind"] == ["test"] and item.get("executable")):
                artifacts.append(Path(item["executable"]).resolve(strict=True))
        if build.wait() or len(artifacts) != 1:
            raise RuntimeError("Expected the compiled Admin actions integration test")
    test, = artifacts
    listed = subprocess.check_output([test, "--list"], cwd=root, env=environment, text=True)
    names = [line.removesuffix(": test") for line in listed.splitlines() if line.endswith(": test")]
    if (not names or len(names) != len(set(names))
            or f"{len(names)} tests, 0 benchmarks" not in listed.splitlines()
            or not {"concurrent_target_versions_and_duplicate_dispatch_are_serialized",
                    "held_admin_lock_cannot_partially_create_an_action"}.issubset(names)):
        raise RuntimeError("Incomplete Admin action test inventory")

    def exercise(name):
        with database_at(environment["ORANGE_TEST_DATABASE_URL"], "orange_admin_action_") as (_, url):
            result = subprocess.run([test, "--exact", name], cwd=root/"services/control-plane", env=dict(environment, ORANGE_TEST_DATABASE_URL=url),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=180)
            exact = f"test {name} ... ok" in result.stdout.splitlines()
            complete = re.search(r"^test result: ok\. 1 passed; 0 failed; 0 ignored;", result.stdout, re.M)
            return name, result.stdout, result.returncode == 0 and exact and bool(complete)

    failures = []
    with ThreadPoolExecutor(max_workers=3) as jobs:
        pending = [(name, jobs.submit(exercise, name)) for name in names]
        for name, case in pending:
            try:
                _, output, passed = case.result()
                print(output, end="", flush=True)
                if not passed:
                    failures.append(name)
            except (OSError, subprocess.SubprocessError, RuntimeError) as error:
                print(f"{name} failed to run: {type(error).__name__}", flush=True)
                failures.append(name)
    if failures:
        raise RuntimeError("Failed Admin action schedules: " + ", ".join(failures))
    print(f"PASS all {len(names)} discovered Admin action cases with independent databases and original concurrent operations", flush=True)
