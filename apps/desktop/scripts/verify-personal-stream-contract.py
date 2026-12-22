#!/usr/bin/env python3.12
"""Check closed personal temporary display, revision and commit separation offline."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT=Path(__file__).resolve().parents[1]
PAIR="/api/v1/automation/text-stream-pairing"
READ="/api/v1/automation/text-stream/orders/{invocation}/jobs/{job}"
COMMIT=READ+"/committed"
LOGIN="/api/v1/auth/desktop-text-stream"


def require(ok,label):
    if not ok:
        raise ValueError(label)


def unique(pairs):
    obj=dict(pairs)
    require(len(obj)==len(pairs),"duplicate contract field")
    return obj


def check(doc):
    paths=doc["paths"]
    require(doc["openapi"]=="3.1.0" and {k:set(v) for k,v in paths.items()}==
        {LOGIN:{"get"},PAIR:{"post","delete"},READ:{"get"},COMMIT:{"get"}},"unexpected method")
    require(doc["components"]["securitySchemes"]=={"TextStreamBearer":{
        "type":"http","scheme":"bearer","bearerFormat":"of1.<uuid-v4>.<64-lowercase-hex>"}},"wrong grant")
    for path in (PAIR,READ,COMMIT):
        for op in paths[path].values():
            require(op["security"]==[{"TextStreamBearer":[]}],"alternate authorization")
    require({p["name"] for p in paths[LOGIN]["get"]["parameters"]}=={"grant","verifier"},"challenge")
    schemas=doc["components"]["schemas"]
    objects={"TextStreamConfirmation":"scope proof","TextStreamApproval":"scope grant_id expires_unix",
        "JobView":"job_id root_budget_id invocation_id execution_state settlement_state reserved charge",
        "PersonalTextResult":"user_id owner_id invocation_id job_id commit_id text text_sha256",
        "Attempt":"id number state","Preview":"sequence text",
        "Observation":"user_id owner_id connection_generation stream_id seq job_version job attempt temporary"}
    require(set(schemas)==set(objects),"unexpected payload type")
    for name,fields in objects.items():
        schema=schemas[name]
        require(schema["additionalProperties"] is False and schema["type"]=="object" and
              set(schema["properties"])==set(schema["required"])==set(fields.split()),"payload "+name)
    for name in ("TextStreamConfirmation","TextStreamApproval"):
        require(schemas[name]["properties"]["scope"]=={"const":"text:stream"},"scope")
    require(schemas["Preview"]["properties"]["text"]["maxLength"]==32768,"prefix limit")
    require(schemas["Observation"]["properties"]["temporary"]=={"oneOf":[{"type":"null"},{"$ref":"#/components/schemas/Preview"}]},"prefix")
    require(schemas["Observation"]["properties"]["attempt"]=={"oneOf":[{"type":"null"},{"$ref":"#/components/schemas/Attempt"}]},"attempt")
    for name,key in [("Preview","sequence"),("Observation","job_version"),("Observation","seq")]:
        field=schemas[name]["properties"][key]
        require(field["type"]=="string" and field["pattern"]=="^[1-9][0-9]{0,18}$","revision")
    for path,reply in [(READ,"Observation"),(COMMIT,"PersonalTextResult")]:
        op=paths[path]["get"]
        required={("path","invocation"),("path","job")}
        if path==READ:
            required.add(("header","x-orange-connection-generation"))
        params=op["parameters"]
        require(len(params)==len(required) and all(p["required"] for p in params) and
                {(p["in"],p["name"].lower()) for p in params}==required,"read binding")
        require(op["responses"]["200"]["content"]=={"application/json":{"schema":{"$ref":"#/components/schemas/"+reply}}},"reply")


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--server-repo",type=Path)
    repo=cli.parse_args().server_repo
    pin=json.loads((ROOT/"config/personal-stream-api.lock.json").read_bytes(),object_pairs_hook=unique)
    source=pin["producer_commit"]
    runtime=json.loads((ROOT/"config/runtime.lock.json").read_bytes())
    require(pin["producer_repository"]=="orange-agent-server" and re.fullmatch("[a-f0-9]{40}",source)
        and pin["source"]=="contracts/openapi/personal-text-stream.v1.json"
        and pin["snapshot"]=="contracts/personal-account/text-stream.v1.json"
        and pin["runtime_commit"]==runtime["origin_commit"]==source,"contract origin")
    data=(ROOT/pin["snapshot"]).read_bytes()
    require(hashlib.sha256(data).hexdigest()==pin["sha256"],"snapshot digest")
    check(json.loads(data,object_pairs_hook=unique))
    if repo:
        require(subprocess.check_output(["git","show",source+":"+pin["source"]],cwd=repo)==data,"producer")
        for name in ["crates/protocol/src/personal_stream.rs","crates/protocol/generation.lock.json","contracts/proto/worker.proto","crates/model-runtime/src/llama.rs"]:
            raw=subprocess.check_output(["git","show",source+":"+name],cwd=repo)
            require(raw==(ROOT/runtime["vendor_directory"]/name).read_bytes(),"Runtime "+name)
    print("PASS isolated preview contract, attempt scope, job watermark and committed result",source)


if __name__=="__main__":
    main()
