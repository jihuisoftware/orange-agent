#!/usr/bin/env python3
"""Actual PostgreSQL action/approval transactions with explicit session fixtures.
OIDC discovery is real; this script does not claim issuance of MFA or device cleanup.
"""
from admin_action_schedules import run_cases
from owned_postgres import database_at
import os
from pathlib import Path
import shutil
import subprocess

ROOT = Path(__file__).resolve().parents[1]
rustup = shutil.which('rustup') or '/opt/homebrew/opt/rustup/bin/rustup'
cargo = Path(subprocess.check_output([rustup, 'which', '--toolchain', 'stable', 'cargo'], text=True).strip())
env = os.environ.copy()
env['PATH'] = str(cargo.parent) + os.pathsep + env.get('PATH', '')
env['ORANGE_TEST_DATABASE_URL'] = (ROOT/'.local/database-url').read_text().strip()
env['ORANGE_TEST_OIDC_CONFIG_FILE'] = str(ROOT/'.local/identity/admin-config.json')
run_cases(cargo,ROOT,env)
common = ["-p", "orange-control-plane", "--locked", "--offline"]
subprocess.run([cargo, "test", *common, "--lib", "policy_pairs"], cwd=ROOT, env=env, check=True)
with database_at(env["ORANGE_TEST_DATABASE_URL"], "orange_admin_identity_") as (_, url):
    subprocess.run([cargo, "test", *common, "--features", "integration-tests", "--test", "admin_identity"],
                   cwd=ROOT, env=dict(env, ORANGE_TEST_DATABASE_URL=url), check=True)
subprocess.run([cargo, "clippy", *common, "--features", "admin-action-schedule-tests",
                "--test", "admin_actions", "--", "-D", "warnings"], cwd=ROOT, env=env, check=True)
print('PASS actual PostgreSQL administrative intent, independent approval, authorization and durable command enqueue; session fixtures, no claimed device completion')
