#!/usr/bin/env python3.12
"""Exercise the newly installed SDKs through an unchanged older User API test server."""
import json
from pathlib import Path
import sys
from account_sdk_acceptance import live

def main():
    script,configuration=sys.argv[1:]
    if Path(script).name!="account_sdk_acceptance.py":
        raise ValueError("Expected the prior User API's SDK client fixture")
    cfg=json.loads(Path(configuration).read_bytes())
    payload=json.load(sys.stdin)
    negotiates=cfg["prior_version"]!="0.1.0"
    report=live(cfg["current"],payload,legacy_server=not negotiates)
    # Only assertion outcomes are retained. Credentials stay in the test process.
    state="revoked" if payload["revoked"] else "authorized"
    dest=Path(configuration).parent/("legacy-"+state+".json")
    with dest.open("x") as stream:
        json.dump(report,stream)
    print(json.dumps(report))
if __name__=="__main__":main()
