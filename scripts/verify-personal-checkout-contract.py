#!/usr/bin/env python3.12
"""Check the desktop sandbox contract offline. A separate producer comparison is optional."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT=Path(__file__).resolve().parents[1]
BASE="/api/v1/automation/test-checkout"

def unique(items):
    result=dict(items)
    if len(result)!=len(items):
        raise ValueError("Duplicate field")
    return result


def check(api):
    routes={
        "/api/v1/auth/desktop-test-checkout":{"get"},BASE+"-pairing":{"post","delete"},
        BASE+"/catalog":{"get"}, BASE+"/return":{"get"},
        BASE+"/orders":{"post"},BASE+"/orders/{order}":{"get"},
        **{BASE+"/orders/{order}/"+name:{"post"} for name in ("session","cancel","reconcile")},
    }
    if api["openapi"]!="3.1.0" or {k:set(v) for k,v in api["paths"].items()}!=routes:
        raise ValueError("Unexpected desktop checkout surface")
    for path,ops in api["paths"].items():
        if path==BASE+"/return":
            if set(ops["get"]["responses"]["200"]["content"])!={"text/plain"} or ops["get"].get("parameters"):
                raise ValueError("Browser returns must have no business parameters")
        elif path.startswith(BASE):
            if any(op["security"]!=[{"CheckoutBearer":[]}] for op in ops.values()):
                raise ValueError("Wrong desktop grant")
    schemas=api["components"]["schemas"]
    for name in ["CheckoutConfirmation","CheckoutApproval"]:
        if schemas[name]["properties"]["scope"]!={"const":"checkout:test"}:
            raise ValueError("Wrong checkout scope")
    catalog=schemas["CheckoutCatalog"]
    if (not {"spending_paused","restricted_orders"}.issubset(catalog["required"])
            or catalog["properties"]["spending_paused"]["type"]!="boolean"
            or catalog["properties"]["restricted_orders"]["items"]!=schemas["TestCheckoutOrder"]["properties"]["order_id"]
            or catalog["properties"]["restricted_orders"]["uniqueItems"] is not True
            or catalog["properties"]["restricted_orders"]["maxItems"]!=20):
        raise ValueError("Missing account or order restrictions")
    if schemas["CheckoutCatalog"]["properties"]["test_mode"]!={"const":True}:
        raise ValueError("Sandbox designation required")
    for action,route in [("create",""),("open","/{order}/session"),("cancel","/{order}/cancel"),("reconcile","/{order}/reconcile")]:
        op=api["paths"][BASE+"/orders"+route]["post"]
        keys=[p for p in op["parameters"] if p["in"]=="header"]
        if len(keys)!=1 or not keys[0]["required"] or keys[0]["name"].lower()!="idempotency-key":
            raise ValueError("Missing idempotency binding")
        ref=op["requestBody"]["content"]["application/json"]["schema"]["$ref"]
        schema=schemas[ref.split("/")[-1]]
        fields={"user_id","owner_id","merchant_id","order_id","offer","action"}
        if (schema["additionalProperties"] is not False or set(schema["required"])!=fields or
                set(schema["properties"])!=fields or schema["properties"]["action"]!={"const":action}):
            raise ValueError("Incorrect order intent")
    regional=schemas["RegionalTerms"]
    required={"region","sku","entity_id","channel","product","base_usd_minor","fx_source","fx_num","fx_den","tax_minor","fx_fee_minor","starts_unix","expires_unix"}
    if (schemas["TestCreditOffer"]["properties"]["regional"]!={"$ref":"#/components/schemas/RegionalTerms"}
            or regional["additionalProperties"] is not False or set(regional["required"])!=required
            or set(regional["properties"])!=required or regional["properties"]["channel"]!={"const":"stripe_test"}
            or regional["properties"]["product"]!={"const":"hosted_inference"}
            or set(regional["properties"]["region"]["enum"])!={"us","eu","jp","cn","hk","sg"}):
        raise ValueError("Unpinned regional quote terms")
    for key in ["amount_minor","microcredits"]:
        if schemas["TestCreditOffer"]["properties"][key]["type"]!="string":
            raise ValueError("Financial counters require exact digits")
    for ref in re.findall(r'"\$ref": "([^"]+)"',json.dumps(api)):
        if not ref.startswith("#/components/schemas/") or ref.split("/")[-1] not in schemas:
            raise ValueError("Unresolved reference")


def check_refunds(repo):
    lock=json.loads((ROOT/"config/personal-refunds-api.lock.json").read_bytes(),object_pairs_hook=unique)
    commit=lock["producer_commit"]
    if (lock["producer_repository"]!="orange-agent-server" or not re.fullmatch("[a-f0-9]{40}",commit)
            or lock["source"]!="contracts/openapi/personal-refunds.v1.json"
            or lock["snapshot"]!="contracts/personal-account/refunds.v1.json"):
        raise ValueError("Invalid refund provenance")
    raw=(ROOT/lock["snapshot"]).read_bytes()
    if hashlib.sha256(raw).hexdigest()!=lock["sha256"] or (repo and
            raw!=subprocess.check_output(["git","show",commit+":"+lock["source"]],cwd=repo)):
        raise ValueError("Refund contract changed")
    document=json.loads(raw,object_pairs_hook=unique)
    paths=document['paths']
    if {route:set(value) for route,value in paths.items()}!={
        "/api/v1/auth/desktop-test-refund":{"get"},
        "/api/v1/automation/test-refund-pairing":{"post","delete"},
        "/api/v1/automation/test-refunds/{order}":{"get","post"},
    }:
        raise ValueError("Unexpected refund operation")
    schemas=document["components"]["schemas"]
    for route,methods in paths.items():
        if route.startswith("/api/v1/automation/") and any(v["security"]!=[{"RefundBearer":[]}] for v in methods.values()):
            raise ValueError("Refund must use a dedicated grant")
    for name in ["RefundApproval","RefundConfirmation"]:
        if schemas[name]["properties"]["scope"]!={"const":"refund:test"}:
            raise ValueError("Refund scope changed")
    intent=schemas["RefundIntent"]
    expected=set("user_id owner_id order_id refund_id currency amount_minor held_microcredits basis action confirmed".split())
    if (set(intent["required"])!=expected or set(intent["properties"])!=expected or intent["additionalProperties"]
            or intent["properties"]["confirmed"]!={"const":True}
            or set(intent["properties"]["action"]["enum"])!={"request","cancel"}):
        raise ValueError("Refund approval no longer bound to the original purchase")
    print("PASS separate refund intent without dispatch permissions",commit)


def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--server-repo",type=Path)
    repo=parser.parse_args().server_repo
    check_refunds(repo)
    lock=json.loads((ROOT/"config/personal-checkout-api.lock.json").read_bytes(),object_pairs_hook=unique)
    commit=lock["producer_commit"]
    if (lock["producer_repository"]!="orange-agent-server" or not re.fullmatch("[a-f0-9]{40}",commit)
            or lock["source"]!="contracts/openapi/personal-checkout.v1.json"
            or lock["snapshot"]!="contracts/personal-account/checkout.v1.json"):
        raise ValueError("Invalid checkout contract provenance")
    raw=(ROOT/lock["snapshot"]).read_bytes()
    if hashlib.sha256(raw).hexdigest()!=lock["sha256"]:
        raise ValueError("Changed checkout snapshot")
    if repo is not None and raw!=subprocess.check_output(["git","show",commit+":"+lock["source"]],cwd=repo):
        raise ValueError("Snapshot differs from producer")
    check(json.loads(raw,object_pairs_hook=unique))
    print("PASS dedicated sandbox checkout contract and read-only return",commit)


if __name__=="__main__":
    main()
