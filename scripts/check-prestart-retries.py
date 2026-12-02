#!/usr/bin/env python3.12
"""Check bounded capacity retries, terminal release, uncertain authority and an in-place schema upgrade over real mTLS."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
from owned_postgres import database

ROOT=Path(__file__).resolve().parents[1]


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--environment",type=Path,default=ROOT/".local")
    parser.add_argument("--bin-directory",type=Path,help="Verified native package binaries for the current gateway and recovery API")
    args=parser.parse_args()
    source=args.environment.resolve(strict=True)/"database-url"
    env={k:v for k,v in os.environ.items() if not k.startswith("ORANGE_")}
    with database(source,"orange_prestart_") as (_,url),database(source,"orange_prestart_old_") as (_,older):
        env.update(ORANGE_TEST_DATABASE_URL=url,ORANGE_TEST_PRESTART_OLD_DATABASE=older,ORANGE_PRESTART_RETRY_TEST="1",CARGO_NET_OFFLINE="true")
        if args.bin_directory:
            env.update(ORANGE_PRESTART_INSTALLED_BIN=str(args.bin_directory.resolve(strict=True)),ORANGE_TEST_USER_CONFIG_FILE=str(source.parent/"identity/user-config.json"))
        cmd=[sys.executable,"scripts/check-worker-session.py"]
        result=subprocess.run(cmd,cwd=ROOT,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=1200)
        print(result.stdout,flush=True)
        result.check_returncode()
        if args.bin_directory and ("installed_prestart_maintenance_recovered" not in result.stdout or result.stdout.count("installed_prestart_gateway_stopped")!=5):raise ValueError("Installed gateway or API check missing")
        if len(set(re.findall(r"^test prestart_retry::(\w+) \.\.\. (?:installed_prestart_[a-z_]+\n)*ok$",result.stdout,re.M)))!=6:
            raise ValueError("Required exact retry and recovery cases did not execute")
    print("PASS six real pre-start controls, including schema 90 upgrade, receipts, fences and balanced development wallet release",flush=True)


if __name__=="__main__":main()
