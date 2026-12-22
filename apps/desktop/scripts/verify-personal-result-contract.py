#!/usr/bin/env python3.12
"""Offline producer pin and authority checks for the personal reply reader."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parents[1]
BASE = "/api/v1/automation/text-result"
PAIR = BASE + "-pairing"
READ = BASE + "/orders/{invocation}/jobs/{job}"
LOGIN = "/api/v1/auth/desktop-text-result"


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate contract key")
    return obj


def require(ok, message):
    if not ok:
        raise ValueError(message)


def check(doc):
    routes = doc["paths"]
    require(doc["openapi"] == "3.1.0" and {k:set(v) for k,v in routes.items()} == {
        LOGIN: {"get"}, PAIR: {"post", "delete"}, READ: {"get"}}, "unexpected result operation")
    require(doc["components"]["securitySchemes"] == {"TextResultBearer": {
        "type":"http", "scheme":"bearer", "bearerFormat":"oy1.<uuid-v4>.<64-lowercase-hex>"}}, "bearer")
    for path in (PAIR, READ):
        for op in routes[path].values():
            require(op["security"] == [{"TextResultBearer":[]}], "wrong grant")
    require([(v["name"],v["in"],v["required"]) for v in routes[READ]["get"]["parameters"]] ==
            [("invocation","path",True),("job","path",True)], "missing order binding")
    require({v["name"] for v in routes[LOGIN]["get"]["parameters"]} == {"grant","verifier"}, "challenge")
    schemas = doc["components"]["schemas"]
    names = {"TextResultConfirmation":"proof scope", "TextResultApproval":"grant_id expires_unix scope",
             "PersonalTextResult":"user_id owner_id invocation_id job_id commit_id text text_sha256"}
    require(set(schemas) == set(names), "unrecognized payload")
    for name,fields in names.items():
        obj = schemas[name]
        require(obj["additionalProperties"] is False and set(obj["required"]) ==
                set(obj["properties"]) == set(fields.split()), "open or incomplete payload")
        if name != "PersonalTextResult":
            require(obj["properties"]["scope"] == {"const":"text:result"}, "scope")
    for section,name in [(routes[PAIR]["post"]["requestBody"],"TextResultConfirmation"),
                         (routes[PAIR]["post"]["responses"]["200"],"TextResultApproval"),
                         (routes[READ]["get"]["responses"]["200"],"PersonalTextResult")]:
        require(section["content"] == {"application/json":{"schema":{"$ref":"#/components/schemas/"+name}}},
                "unexpected payload reference")
    fields = schemas["PersonalTextResult"]["properties"]
    require(all(v["type"] == "string" for v in fields.values()) and fields["text"]["maxLength"] == 1048576
            and fields["text_sha256"]["pattern"] == "^[0-9a-f]{64}$", "text integrity rules")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--server-repo",type=Path)
    repo = parser.parse_args().server_repo
    pin = json.loads((ROOT/"config/personal-result-api.lock.json").read_bytes(),object_pairs_hook=unique)
    runtime = json.loads((ROOT/"config/runtime.lock.json").read_bytes(),object_pairs_hook=unique)
    rev = pin["producer_commit"]
    require(re.fullmatch("[0-9a-f]{40}",rev) and rev == runtime["origin_commit"] == pin["runtime_commit"] and
            pin["producer_repository"] == "orange-agent-server" and
            pin["source"] == "contracts/openapi/personal-text-result.v1.json" and
            pin["snapshot"] == "contracts/personal-account/text-result.v1.json", "result API provenance")
    raw = (ROOT/pin["snapshot"]).read_bytes()
    require(hashlib.sha256(raw).hexdigest() == pin["sha256"], "contract digest")
    check(json.loads(raw,object_pairs_hook=unique))
    module = "crates/protocol/src/personal_result.rs"
    release = ROOT/runtime["vendor_directory"]
    expected = json.loads((release/"release-manifest.json").read_bytes(),object_pairs_hook=unique)
    rust = (release/module).read_bytes()
    require(expected["origin_commit"] == rev and
            hashlib.sha256(rust).hexdigest() == expected["content_sha256"][module],"Rust projection digest")
    if repo is not None:
        for path,data in [(pin["source"],raw),(module,rust)]:
            require(subprocess.check_output(["git","show",rev+":"+path],cwd=repo) == data,"producer mismatch")
    print("PASS pinned personal text result grant, answer contract and Rust projection",rev)


if __name__ == "__main__":
    main()
