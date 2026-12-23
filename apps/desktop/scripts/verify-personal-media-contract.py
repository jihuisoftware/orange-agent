#!/usr/bin/env python3.12
"""Offline media interface, approval, schema, source and decoder dependency checks."""
from pathlib import Path
import argparse
import hashlib
import json
import re
import subprocess
import tomllib

ROOT=Path(__file__).resolve().parents[1]
BASE="/api/v1/automation/media"
ENTRY=BASE+"/uploads/{upload}"
CONTENT=ENTRY+"/{version}"
LOGIN="/api/v1/auth/desktop-media"
PAIR=BASE+"-pairing"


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
        {LOGIN:{"get"},PAIR:{"post","delete"},BASE:{"get"},ENTRY:{"get","put"},CONTENT:{"get","delete"}},"unexpected method")
    require(doc["components"]["securitySchemes"]=={"MediaBearer":{
        "type":"http","scheme":"bearer","bearerFormat":"om1.<uuid-v4>.<64-lowercase-hex>"}},"wrong grant")
    for path in (PAIR,BASE,ENTRY,CONTENT):
        for op in paths[path].values():
            require(op["security"]==[{"MediaBearer":[]}],"alternate authorization")
    require({p["name"] for p in paths[LOGIN]["get"]["parameters"]}=={"grant","verifier"},"challenge")
    schemas=doc["components"]["schemas"]
    objects={"MediaConfirmation":"scope proof","MediaApproval":"scope grant_id expires_unix",
        "Capabilities":"formats png_bytes png_side png_pixels wav_bytes wav_seconds text_bytes staging_seconds published_seconds",
        "Artifact":"upload_id artifact_id version_id owner_id sha256 size_bytes media_type state",
        "Retention":"artifact_id version_id basis anchor_unix due_unix protected_by_reference",
        "MediaRow":"file retention expired","Page":"user_id owner_id capabilities data next_cursor"}
    require(set(schemas)==set(objects),"unexpected payload type")
    for name,fields in objects.items():
        schema=schemas[name]
        require(schema["additionalProperties"] is False and schema["type"]=="object" and
              set(schema["properties"])==set(schema["required"])==set(fields.split()),"payload "+name)
    for name in ("MediaConfirmation","MediaApproval"):
        require(schemas[name]["properties"]["scope"]=={"const":"media:manage"},"scope")
    caps=schemas["Capabilities"]["properties"]
    for name,expected in dict(png_bytes=16777216,png_side=4096,png_pixels=8388608,wav_bytes=16777216,
                               wav_seconds=600,text_bytes=65536,staging_seconds=3600,published_seconds=86400).items():
        require(caps[name]=={"const":expected},"limit "+name)
    formats={"image/png","audio/wav","text/plain"}
    require(set(caps["formats"]["items"]["enum"])==formats==set(schemas["Artifact"]["properties"]["media_type"]["enum"]),"types")
    require(schemas["Page"]["properties"]["data"]["maxItems"]==16,"page size")
    for path,method,action in [(ENTRY,"put","upload"),(CONTENT,"delete","delete")]:
        fields=paths[path][method]["parameters"]
        required={"idempotency-key","x-orange-user","x-orange-owner","x-orange-media-consent"}
        if action=="upload":
            required|={"x-orange-sha256","content-length"}
        headers={p["name"].lower():p["schema"] for p in fields if p["in"]=="header"}
        require(all(p["required"] for p in fields) and set(headers)==required and
            headers["x-orange-media-consent"]=={"const":action+"_personal_attachment_v1"},"approval")
    for op in paths[CONTENT].values():
        require({p["name"] for p in op["parameters"] if p["in"]=="path" and p["required"]}=={"upload","version"},"version binding")
    require(set(paths[ENTRY]["put"]["requestBody"]["content"])==formats,"body")
    require(set(paths[CONTENT]["get"]["responses"]["200"]["content"])=={"application/octet-stream"},"download")
    require("410" in paths[CONTENT]["get"]["responses"],"expiry")


def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--server-repo",type=Path)
    repo=cli.parse_args().server_repo
    pin=json.loads((ROOT/"config/personal-media-api.lock.json").read_bytes(),object_pairs_hook=unique)
    source=pin["producer_commit"]
    runtime=json.loads((ROOT/"config/runtime.lock.json").read_bytes())
    require(pin["producer_repository"]=="orange-agent" and re.fullmatch("[a-f0-9]{40}",source)
        and pin["source"]=="server/contracts/openapi/personal-media.v1.json"
        and pin["snapshot"]=="contracts/personal-account/media.v1.json"
        and pin["runtime_commit"]==runtime["origin_commit"]==source,"source binding")
    raw=(ROOT/pin["snapshot"]).read_bytes()
    require(hashlib.sha256(raw).hexdigest()==pin["sha256"],"snapshot")
    check(json.loads(raw,object_pairs_hook=unique))
    workspace=ROOT.parents[1]
    def dependencies(lock):
        return {(v["name"],v["version"]):v.get("checksum") for v in tomllib.loads(lock.read_text())["package"]}
    # Decoder pins come from the verified root or scoped desktop lock.
    from shared_inputs import verify
    verify()
    upstream={(name,version):digest for name,version,digest in pin["decoder_checksums"]}
    desktop=dependencies(workspace/"Cargo.lock")
    for item in ["png","crc32fast","fdeflate","flate2","miniz_oxide","simd-adler32","zlib-rs"]:
        selected=[k for k in desktop if k[0]==item]
        require(selected and all(desktop[k] and desktop[k]==upstream.get(k) for k in selected),"decoder "+item)
    if repo:
        require(subprocess.check_output(["git","show",source+":"+pin["source"]],cwd=repo)==raw,"different producer")
        for name in ("core/protocol/src/personal_media.rs","core/model-runtime/src/personal_media.rs"):
            require(subprocess.check_output(["git","show",source+":"+name],cwd=repo)==(workspace/name).read_bytes(),"shared decoder")
    print("PASS private attachment scope, formats, original version, consent, limits and seven decoder dependencies",source)


if __name__=="__main__":
    main()
