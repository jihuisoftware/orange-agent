#!/usr/bin/env python3.12
"""Check the desktop's pinned personal text protocol and its closed, two-stage consent surface."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
BASE = "/api/v1/automation/text-order"
SECURITY = [{"TextOrderBearer": []}]


def unique(items):
    obj = dict(items)
    if len(obj) != len(items):
        raise ValueError("Duplicate contract field")
    return obj


def check(api):
    routes = {
        "/api/v1/auth/desktop-text-order": {"get"},
        BASE + "-pairing": {"post", "delete"},
        **{BASE + "/" + suffix: {"get"} for suffix in ("models", "capacity", "budgets", "orders/{invocation}")},
        BASE + "/review": {"post"}, BASE + "/submit": {"post"},
    }
    if api["openapi"] != "3.1.0" or {k: set(v) for k, v in api["paths"].items()} != routes:
        raise ValueError("Unexpected order route or method")
    for path, actions in api["paths"].items():
        for operation in actions.values():
            if path.startswith(BASE) and operation["security"] != SECURITY:
                raise ValueError("Unexpected order credential")
    schemas = api["components"]["schemas"]
    for name, required in {
        "Prepare": "user_id owner_id invocation_id root_budget_id price_version placement output_limit prompt consent",
        "Review": "terms observed_unix budget_remaining available",
        "Terms": "user_id owner_id input_version_id input_sha256 quote placement node_id input_price output_price fee_bps",
        "Sources": "gift earned purchased", "Approval": "terms hold consent",
        "JobView": "job_id root_budget_id invocation_id execution_state settlement_state reserved charge",
    }.items():
        record = schemas[name]
        if (set(record["properties"]) != set(required.split()) or
                set(record["required"]) != set(record["properties"]) or record["additionalProperties"] is not False):
            raise ValueError("Unexpected fields in " + name)
    for name in ("TextOrderConfirmation", "TextOrderApproval"):
        if schemas[name]["properties"]["scope"] != {"const": "text:order"}:
            raise ValueError("Unexpected pairing scope")
    for action, request, response, consent in [
        ("review", "Prepare", "Review", "upload_single_message_for_quote_v1"),
        ("submit", "Approval", "JobView", "remote_text_and_personal_hold_v1"),
    ]:
        post = api["paths"][BASE + "/" + action]["post"]
        key, = post["parameters"]
        if (key["in"], key["name"].lower(), key["required"]) != ("header", "idempotency-key", True):
            raise ValueError("Invocation binding missing")
        for section, expected in [(post["requestBody"], request), (post["responses"]["200"], response)]:
            if section["content"]["application/json"]["schema"] != {"$ref": "#/components/schemas/" + expected}:
                raise ValueError("Order request or receipt type changed")
        if schemas[request]["properties"]["consent"] != {"const": consent}:
            raise ValueError("Unexpected order consent")
    for field in schemas["Sources"]["properties"].values():
        if field["type"] != "string" or not field["pattern"]:
            raise ValueError("Imprecise financial amount")
    for ref in re.findall(r'"\$ref": "([^"]+)"', json.dumps(api)):
        if not ref.startswith("#/components/schemas/") or ref.split("/")[-1] not in schemas:
            raise ValueError("Unresolved reference")


def check_dialogue(server):
    pin=json.loads((ROOT/'config/personal-delivery-reviews.lock.json').read_bytes(),object_pairs_hook=unique)
    if (pin['producer_repository']!='orange-agent-server' or not re.fullmatch('[a-f0-9]{40}',pin['producer_commit'])
            or pin['source']!='contracts/openapi/personal-delivery-reviews.v1.json'
            or pin['snapshot']!='contracts/personal-account/delivery-reviews.v1.json'):
        raise ValueError('Invalid delivery review source')
    raw=(ROOT/pin['snapshot']).read_bytes()
    if hashlib.sha256(raw).hexdigest()!=pin['sha256']:
        raise ValueError('Delivery review schema changed')
    if server and raw!=subprocess.check_output(['git','show',pin['producer_commit']+':'+pin['source']],cwd=server):
        raise ValueError('Review schema differs from its producer')
    doc=json.loads(raw,object_pairs_hook=unique)
    login='/api/v1/auth/desktop-delivery-review'
    pairing='/api/v1/automation/delivery-review-pairing'
    reviews='/api/v1/automation/delivery-reviews'
    if {k:set(v) for k,v in doc['paths'].items()}!={login:{'get'},pairing:{'post','delete'},reviews:{'get','post'}}:
        raise ValueError('Unexpected delivery review route')
    for path in (reviews,pairing):
        for operation in doc['paths'][path].values():
            if operation.get('security')!=[{'DeliveryReviewBearer':[]}]:
                raise ValueError('Unexpected review authority')
    schemas=doc['components']['schemas']
    if (schemas['DeliveryReviewConfirmation']['properties']['scope']!={'const':'delivery:review'}
            or schemas['Position']['properties']['confirmed']!={'const':True}
            or set(schemas['Position']['properties'])!={'ticket','basis','position','confirmed'}
            or schemas['Page']['properties']['items']['maxItems']!=12
            or schemas['Evidence']['additionalProperties'] is not False):
        raise ValueError('Review authority, evidence or consent changed')
    print('PASS pinned non-monetary delivery review contract',pin['producer_commit'])


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("--server-repo", type=Path)
    repo = cli.parse_args().server_repo
    check_dialogue(repo)
    pin = json.loads((ROOT / "config/personal-order-api.lock.json").read_bytes(),object_pairs_hook=unique)
    runtime = json.loads((ROOT / "config/runtime.lock.json").read_bytes())
    if (pin["producer_repository"] != "orange-agent-server" or not re.fullmatch("[a-f0-9]{40}",pin["producer_commit"])
            or pin["source"] != "contracts/openapi/personal-text-order.v1.json"
            or pin["snapshot"] != "contracts/personal-account/text-order.v1.json"
            or pin["runtime_commit"] != runtime["origin_commit"]):
        raise ValueError("Invalid order contract provenance")
    raw = (ROOT / pin["snapshot"]).read_bytes()
    if hashlib.sha256(raw).hexdigest() != pin["sha256"]:
        raise ValueError("Order API snapshot digest mismatch")
    if repo is not None:
        for path, expected in [(pin["source"], raw),("crates/protocol/src/personal_order.rs",
                (ROOT / runtime["vendor_directory"] / "crates/protocol/src/personal_order.rs").read_bytes())]:
            if subprocess.check_output(["git","show",pin["producer_commit"] + ":" + path],cwd=repo) != expected:
                raise ValueError("Order contract diverged from pinned producer")
    check(json.loads(raw, object_pairs_hook=unique))
    print("PASS personal text order contract, independent upload and spending consents",pin["producer_commit"])


if __name__ == "__main__":
    main()
