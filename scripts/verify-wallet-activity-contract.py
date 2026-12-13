#!/usr/bin/env python3.12
"""Verify the pinned read-only personal wallet contract independently of any running server."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT=Path(__file__).resolve().parents[1]
BASE="/api/v1/automation/wallet-activity"


def unique(items):
    obj=dict(items)
    if len(obj)!=len(items):
        raise ValueError("Duplicate field")
    return obj


def check(api):
    routes={"/api/v1/auth/desktop-wallet-activity":{"get"}, BASE+"-pairing":{"post","delete"}, BASE:{"get"}}
    if api["openapi"]!="3.1.0" or {k:set(v) for k,v in api["paths"].items()}!=routes:
        raise ValueError("Unexpected activity API surface")
    for path in [BASE,BASE+"-pairing"]:
        if any(op["security"]!=[{"ActivityBearer":[]}] for op in api["paths"][path].values()):
            raise ValueError("Unexpected credentials")
    get=api["paths"][BASE]["get"]
    if {p["name"] for p in get["parameters"]}!={"category","after"} or "requestBody" in get:
        raise ValueError("Unexpected activity filters")
    if get["responses"]["200"]["content"]["application/json"]["schema"]!={"$ref":"#/components/schemas/WalletActivityPage"}:
        raise ValueError("Unexpected activity response")
    schemas=api["components"]["schemas"]
    for name in ["ActivityConfirmation","ActivityApproval","WalletActivityPage"]:
        if schemas[name]["properties"]["scope"]!={"const":"wallet:activity"}:
            raise ValueError("Unexpected grant scope")
    for name,fields in {
        "WalletActivityPage":"scope user_id owner_id category balances data next_cursor",
        "ActivityBalance":"gift earned purchased reserved_gift reserved_earned reserved_purchased pending_earned refund_held",
        "WalletMovement":"reference recorded_unix related_reference kind net_microcredits changes order_id refund",
        "ActivityChange":"bucket delta",
        "ActivityRefund":"refund_id state amount_minor held_microcredits currency",
    }.items():
        schema=schemas[name]
        if schema["additionalProperties"] is not False or set(schema["required"])!=set(fields.split()) or set(schema["properties"])!=set(fields.split()):
            raise ValueError("Unexpected financial data "+name)
    if schemas["WalletActivityPage"]["properties"]["data"]["maxItems"]!=16:
        raise ValueError("Unexpected page size")
    for name,props in (("ActivityBalance",list(schemas["ActivityBalance"]["properties"])),("ActivityChange",["delta"]),
                       ("WalletMovement",["net_microcredits"]),("ActivityRefund",["held_microcredits","amount_minor"])):
        for prop in props:
            field=schemas[name]["properties"][prop]
            if field["type"]!="string" or not field.get("pattern"):
                raise ValueError("Expected exact decimal "+prop)
    for ref in re.findall(r'"\$ref": "([^"]+)"',json.dumps(api)):
        if not ref.startswith("#/components/schemas/") or ref.split("/")[-1] not in schemas:
            raise ValueError("Invalid reference")


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--server-repo",type=Path)
    repo=parser.parse_args().server_repo
    pin=json.loads((ROOT/"config/personal-wallet-activity-api.lock.json").read_bytes(),object_pairs_hook=unique)
    commit=pin["producer_commit"]
    if not re.fullmatch("[a-f0-9]{40}",commit) or pin["producer_repository"]!="orange-agent-server" or pin["source"]!="contracts/openapi/personal-wallet-activity.v1.json" or pin["snapshot"]!="contracts/personal-account/wallet-activity.v1.json":
        raise ValueError("Invalid wallet pin")
    raw=(ROOT/pin["snapshot"]).read_bytes()
    if hashlib.sha256(raw).hexdigest()!=pin["sha256"]:
        raise ValueError("Wallet snapshot digest changed")
    if repo and raw!=subprocess.check_output(["git","show",commit+":"+pin["source"]],cwd=repo):
        raise ValueError("Snapshot differs from producer")
    check(json.loads(raw,object_pairs_hook=unique))
    print("PASS pinned personal-only read scope and closed wallet schemas",commit)


if __name__=="__main__":
    main()
