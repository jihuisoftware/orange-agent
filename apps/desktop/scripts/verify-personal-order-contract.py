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
        BASE + "/first-budget": {"post"},
        BASE + "/review": {"post"}, BASE + "/submit": {"post"},
    }
    if api["openapi"] != "3.1.0" or {k: set(v) for k, v in api["paths"].items()} != routes:
        raise ValueError("Unexpected order route or method")
    for path, actions in api["paths"].items():
        for operation in actions.values():
            if path.startswith(BASE) and operation["security"] != SECURITY:
                raise ValueError("Unexpected order credential")
    first = api["paths"][BASE + "/first-budget"]["post"]
    header, = first["parameters"]
    data = first["requestBody"]
    body = data["content"]["application/json"]["schema"]
    fields = {"owner_id", "user_id", "limit", "confirmed"}
    if (header != {"in": "header", "name": "Idempotency-Key", "required": True,
                   "schema": {"type": "string", "const": "first-personal-budget"}}
            or data["required"] is not True or body["type"] != "object"
            or body["additionalProperties"] is not False or set(body["required"]) != fields
            or set(body["properties"]) != fields
            or body["properties"]["confirmed"] != {"type": "boolean", "const": True}
            or body["properties"]["limit"]["type"] != "string"
            or body["properties"]["limit"]["pattern"] != r"^[1-9][0-9]{0,18}$"
            or first["responses"]["200"]["content"]["application/json"]["schema"] !=
            {"$ref": "#/components/schemas/Budget"}):
        raise ValueError("First budget must be a separate confirmed, idempotent request")
    schemas = api["components"]["schemas"]
    for name, required in {
        "Prepare": "user_id owner_id invocation_id root_budget_id price_version placement output_limit prompt consent",
        "Review": "terms observed_unix budget_remaining available",
        "Selection": "offer_id provider_alias source valid_until",
        "Terms": "user_id owner_id input_version_id input_sha256 quote placement node_id input_price output_price fee_bps",
        "Sources": "gift earned purchased", "Approval": "terms hold consent",
        "JobView": "job_id root_budget_id invocation_id execution_state settlement_state reserved charge",
    }.items():
        record = schemas[name]
        optional={"selection"} if name=="Terms" else set()
        if (set(record["properties"]) != set(required.split()) | optional or
                set(record["required"]) != set(required.split()) or record["additionalProperties"] is not False):
            raise ValueError("Unexpected fields in " + name)
    if (schemas["Terms"]["properties"]["selection"]["$ref"]!="#/components/schemas/Selection"
            or schemas["Selection"]["properties"]["source"]["enum"]!=["friend_grant","public_listing"]):
        raise ValueError("Unknown personal order authority")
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


def check_directory(server, runtime):
    pin=json.loads((ROOT/"config/personal-directory-api.lock.json").read_bytes(),object_pairs_hook=unique)
    commit=pin["producer_commit"]
    if (pin["producer_repository"]!="orange-agent" or not re.fullmatch("[a-f0-9]{40}",commit)
            or pin["runtime_commit"]!=runtime["origin_commit"] or pin["source"]!="server/contracts/openapi/personal-directory.v1.json"
            or pin["snapshot"]!="contracts/personal-account/directory.v1.json"):
        raise ValueError("Invalid directory contract provenance")
    raw=(ROOT/pin["snapshot"]).read_bytes()
    if hashlib.sha256(raw).hexdigest()!=pin["sha256"]:
        raise ValueError("Personal directory digest mismatch")
    if server:
        src="core/protocol/src/personal_sharing.rs"
        for path,body in [(pin["source"],raw),(src,(ROOT.parents[1]/src).read_bytes())]:
            if subprocess.check_output(["git","show",commit+":"+path],cwd=server)!=body:
                raise ValueError("Personal directory differs from producer")
    api=json.loads(raw,object_pairs_hook=unique)
    if set(api["paths"])!={"/network/v1/offers/search","/network/v1/offers/check","/network/v1/offers/match","/network/v1/offers/review","/network/v1/offers/status"}:
        raise ValueError("Unexpected directory operations")
    lookup=api["paths"]["/network/v1/offers/check"]
    op=lookup["post"]
    expected={"search":{"$ref":"#/components/schemas/Search"},
              "selection":{"$ref":"./personal-text-order.v1.json#/components/schemas/Selection"}}
    signature={"type":"string","pattern":"^[a-f0-9]{64}$"}
    def closed(schema,fields):
        return (schema["type"]=="object" and schema["additionalProperties"] is False
                and set(schema["required"])==set(fields) and schema["properties"]==fields)
    if (set(lookup)!={"post"} or op["security"]!=[{"personalOrder":[]}]
            or op["requestBody"]["required"] is not True or "409" not in op["responses"]
            or not closed(op["requestBody"]["content"]["application/json"]["schema"],expected)
            or not closed(op["responses"]["200"]["content"]["application/json"]["schema"],
                          {"offer_id":signature,"rate":signature})):
        raise ValueError("Unexpected pre-upload offer check contract")
    status=api["paths"]["/network/v1/offers/status"]
    if (set(status)!={"get"} or status["get"]["security"]!=[{"personalOrder":[]}]
            or "requestBody" in status["get"] or
            status["get"]["responses"]["200"]["content"]["application/json"]["schema"]!={"$ref":"#/components/schemas/QuotaStatus"}):
        raise ValueError("Quota status must be read-only and personal")
    for suffix,kind in [("search","Search"),("match","RegionalSearch"),("review","SelectedReview")]:
        path=api["paths"]["/network/v1/offers/"+suffix]
        if (set(path)!={"post"} or path["post"]["security"]!=[{"personalOrder":[]}]
                or path["post"]["requestBody"]["content"]["application/json"]["schema"]!={"$ref":"#/components/schemas/"+kind}):
            raise ValueError("Incorrect order scope or payload")
    schemas=api["components"]["schemas"]
    for key,names in {
            "RegionalSearch":"search additional_regions model_sha256",
            "RegionalMatch":"regions directory model",
            "MatchedModel":"modality model_version model_sha256 repository revision license context_tokens max_request_bytes offers",
            "MatchedPrice":"price_version model_version node_id meter_profile_digest input_price output_price output_limit fee_bps",
            "Scope":"friends public",
            "QuotaStatus":"version user_id owner_id mode sandbox_funds routes",
            "QuotaRoute":"source provider_alias region ends_unix jobs_left amount_left held spent eligible free",
            "Search":"scope region model_version input_units output_limit maximum preference",
            "SelectedReview":"user_id owner_id invocation_id root_budget_id search selection prompt consent",
            "Candidate":"offer_id provider_alias source model_version model_sha256 price_key region estimated_maximum estimated_ms valid_until",
    }.items():
        schema=schemas[key]
        if (schema["additionalProperties"] is not False or set(schema["properties"])!=set(names.split())
                or set(schema["required"])!=set(names.split())):
            raise ValueError("Unexpected directory fields: "+key)
    match=api["paths"]["/network/v1/offers/match"]["post"]["responses"]
    extra=schemas["RegionalSearch"]["properties"]["additional_regions"]
    if (match["200"]["content"]["application/json"]["schema"]!={"$ref":"#/components/schemas/RegionalMatch"}
            or "409" not in match or extra["uniqueItems"] is not True or extra["maxItems"]!=3
            or schemas["RegionalMatch"]["properties"]["regions"]["maxItems"]!=4
            or schemas["MatchedModel"]["properties"]["offers"]["maxItems"]!=10
            or schemas["MatchedPrice"]["properties"]["node_id"]["pattern"]!=r"^offer\.[0-9a-f]{64}$"
            or schemas["MatchedPrice"]["properties"]["price_version"]["pattern"]!="^[0-9a-f]{64}$"):
        raise ValueError("Regional visibility or rate masking changed")
    fields=schemas["SelectedReview"]["properties"]
    if (fields["consent"]!={"const":"upload_single_message_for_quote_v1"}
            or fields["selection"]!={"$ref":"./personal-text-order.v1.json#/components/schemas/Selection"}):
        raise ValueError("Missing upload or source binding")


def main():
    cli = argparse.ArgumentParser()
    cli.add_argument("--server-repo", type=Path)
    repo = cli.parse_args().server_repo
    check_dialogue(repo)
    pin = json.loads((ROOT / "config/personal-order-api.lock.json").read_bytes(),object_pairs_hook=unique)
    runtime = json.loads((ROOT / "config/runtime.lock.json").read_bytes())
    if (pin["producer_repository"] != "orange-agent" or not re.fullmatch("[a-f0-9]{40}",pin["producer_commit"])
            or pin["source"] != "server/contracts/openapi/personal-text-order.v1.json"
            or pin["snapshot"] != "contracts/personal-account/text-order.v1.json"
            or pin["runtime_commit"] != runtime["origin_commit"]):
        raise ValueError("Invalid order contract provenance")
    raw = (ROOT / pin["snapshot"]).read_bytes()
    if hashlib.sha256(raw).hexdigest() != pin["sha256"]:
        raise ValueError("Order API snapshot digest mismatch")
    if repo is not None:
        for path, expected in [(pin["source"], raw),("core/protocol/src/personal_order.rs",
                (ROOT.parents[1] / "core/protocol/src/personal_order.rs").read_bytes())]:
            if subprocess.check_output(["git","show",pin["producer_commit"] + ":" + path],cwd=repo) != expected:
                raise ValueError("Order contract diverged from pinned producer")
    check(json.loads(raw, object_pairs_hook=unique))
    check_directory(repo,runtime)
    print("PASS personal text order contract, independent upload and spending consents",pin["producer_commit"])


if __name__ == "__main__":
    main()
