#!/usr/bin/env python3.12
"""Check closed personal cancellation scope, methods, consent and revision headers offline."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

ROOT=Path(__file__).resolve().parents[1]
PAIR="/api/v1/automation/text-cancel-pairing"
READ="/api/v1/automation/text-cancel/orders/{invocation}/jobs/{job}"
CANCEL=READ+"/cancel"
LOGIN="/api/v1/auth/desktop-text-cancel"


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
        {LOGIN:{"get"},PAIR:{"post","delete"},READ:{"get"},CANCEL:{"post"}},"unexpected method")
    require(doc["components"]["securitySchemes"]=={"TextCancelBearer":{
        "type":"http","scheme":"bearer","bearerFormat":"oz1.<uuid-v4>.<64-lowercase-hex>"}},"wrong grant")
    for path in (PAIR,READ,CANCEL):
        for op in paths[path].values():
            require(op["security"]==[{"TextCancelBearer":[]}],"alternate authorization")
    require({p["name"] for p in paths[LOGIN]["get"]["parameters"]}=={"grant","verifier"},"challenge")
    schemas=doc["components"]["schemas"]
    objects={"TextCancelConfirmation":"scope proof","TextCancelApproval":"scope grant_id expires_unix",
        "JobView":"job_id root_budget_id invocation_id execution_state settlement_state reserved charge",
        "CancellationStatus":"user_id owner_id version job","CancelPersonalText":"user_id owner_id consent"}
    require(set(schemas)==set(objects),"unexpected payload type")
    for name,fields in objects.items():
        schema=schemas[name]
        require(schema["additionalProperties"] is False and schema["type"]=="object" and
              set(schema["properties"])==set(schema["required"])==set(fields.split()),"payload "+name)
    for name in ("TextCancelConfirmation","TextCancelApproval"):
        require(schemas[name]["properties"]["scope"]=={"const":"text:cancel"},"scope")
    require(schemas["CancelPersonalText"]["properties"]["consent"]=={"const":"cancel_personal_text_v1"},"consent")
    require(schemas["CancellationStatus"]["properties"]["job"]=={"$ref":"#/components/schemas/JobView"},"job")
    post=paths[CANCEL]["post"]
    for op,write in [(paths[READ]["get"],False),(post,True)]:
        required={("path","invocation"),("path","job")}
        if write:
            required.update({("header","idempotency-key"),("header","x-orange-expected-job-version")})
        params=op["parameters"]
        require(len(params)==len(required) and all(p["required"] for p in params) and
                {(p["in"],p["name"].lower()) for p in params}==required,"preconditions")
        require(op["responses"]["200"]["content"]=={"application/json":{"schema":{"$ref":"#/components/schemas/CancellationStatus"}}},"status")
    require({"409","412","401","403","404","422","503"}.issubset(post["responses"]),"unknown cancellation outcome")
    require(post["requestBody"]=={"required":True,"content":{"application/json":{"schema":{"$ref":"#/components/schemas/CancelPersonalText"}}}},"request")


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--server-repo",type=Path)
    repo=cli.parse_args().server_repo
    pin=json.loads((ROOT/"config/personal-cancel-api.lock.json").read_bytes(),object_pairs_hook=unique)
    source=pin["producer_commit"]
    runtime=json.loads((ROOT/"config/runtime.lock.json").read_bytes())
    require(pin["producer_repository"]=="orange-agent" and re.fullmatch("[a-f0-9]{40}",source)
        and pin["source"]=="server/contracts/openapi/personal-text-cancel.v1.json"
        and pin["snapshot"]=="contracts/personal-account/text-cancel.v1.json"
        and pin["runtime_commit"]==runtime["origin_commit"],"contract origin")
    data=(ROOT/pin["snapshot"]).read_bytes()
    require(hashlib.sha256(data).hexdigest()==pin["sha256"],"snapshot digest")
    check(json.loads(data,object_pairs_hook=unique))
    if repo:
        require(subprocess.check_output(["git","show",source+":"+pin["source"]],cwd=repo)==data,"producer")
        subprocess.run(["git","diff","--quiet",pin["runtime_commit"],source,"--","core","Cargo.lock","Cargo.toml","server/contracts/proto"],cwd=repo,check=True)
    print("PASS dedicated cancellation authorization, exact consent and versioned writes",source)


if __name__=="__main__":
    main()
