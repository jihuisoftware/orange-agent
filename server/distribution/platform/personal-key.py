#!/usr/bin/env python3
"""Prepare a private local credential and emit its repeatable user-session HTTP request."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import stat
import sys
import unicodedata
import uuid

SCOPES = {
    "jobs:read": ("oj1","orange-personal-job-recovery-v1","job-recovery-grants"),
    "wallet:read": ("oa1","orange-personal-automation-v1","api-keys"),
    "budgets:read": ("oa1","orange-personal-automation-v1","api-keys"),
    "earnings:read": ("oe1","orange-provider-income-v1","earnings-keys"),
}
MAX_BYTES = 8192


def key_id(value):
    parsed = uuid.UUID(value)
    if str(parsed) != value or parsed.version != 4 or parsed.variant != uuid.RFC_4122:
        raise ValueError("Expected a canonical UUIDv4")
    return value


def validate(record):
    if type(record) is not dict or set(record) != {"version","credential","scope","label","ttl_seconds","replaces"}:
        raise ValueError("Unknown local credential format")
    if type(record["version"]) is not int or record["version"] != 1 or record["scope"] not in SCOPES:
        raise ValueError("Unknown credential version or scope")
    label = record["label"]
    if not isinstance(label,str) or not 1 <= len(label) <= 64 or label != label.strip() or any(unicodedata.category(c) in ("Cc","Cs") for c in label):
        raise ValueError("Invalid key label")
    if type(record["ttl_seconds"]) is not int or not 60 <= record["ttl_seconds"] <= 2592000:
        raise ValueError("Invalid key lifetime")
    token = record["credential"]
    if not isinstance(token,str) or len(token)!=105:
        raise ValueError("Invalid credential")
    prefix, identity, secret = token.split(".")
    if prefix != SCOPES[record["scope"]][0] or not re.fullmatch(r"[0-9a-f]{64}",secret):
        raise ValueError("Credential family or encoding mismatch")
    identity = key_id(identity)
    previous = record["replaces"]
    if previous is not None and (not isinstance(previous,str) or key_id(previous)==identity):
        raise ValueError("Invalid predecessor")
    if record["scope"] == "jobs:read" and (previous is not None or record["ttl_seconds"] != 600):
        raise ValueError("A job grant is session-bound, lasts at most 600 seconds and has no rotation operation")
    return identity


def intent(record, withdraw=False):
    identity = validate(record)
    _,audience,route = SCOPES[record["scope"]]
    path = "/api/v1/account/"+route+"/"
    request = {"method":"DELETE" if withdraw else "PUT","path":path+identity,"headers":{"Idempotency-Key":identity}}
    if not withdraw:
        if record["replaces"]:
            request["path"] = path+record["replaces"]+"/replacements/"+identity
        request["headers"]["Content-Type"] = "application/json"
        request["body"] = dict(scope=record["scope"], label=record["label"], ttl_seconds=record["ttl_seconds"],
                               audience=audience, verifier=hashlib.sha256(record["credential"].encode("ascii")).hexdigest())
        if record["scope"] == "jobs:read":
            # Grant lifetime is enforced by the API. Its label stays on the local device.
            del request["body"]["label"], request["body"]["ttl_seconds"]
    return request


def parent_directory(path):
    fd = os.open(path.parent,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    info = os.fstat(fd)
    if info.st_uid != os.geteuid() or info.st_mode & 0o022 or path.name in ("",".",".."):
        os.close(fd)
        raise ValueError("Use a directory owned by the current user without group or other write access")
    return fd


def store(path, record):
    data = (json.dumps(record,ensure_ascii=False)+"\n").encode("utf-8")
    parent = parent_directory(path)
    temporary = ".orange-key-"+secrets.token_hex(16)
    try:
        fd = os.open(temporary,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600,dir_fd=parent)
        try:
            with os.fdopen(fd,"wb") as stream:
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            # Atomic publication also refuses existing files and symlinks.
            os.link(temporary,path.name,src_dir_fd=parent,dst_dir_fd=parent,follow_symlinks=False)
        finally:
            os.unlink(temporary,dir_fd=parent)
        os.fsync(parent)
    finally:
        os.close(parent)


def unique(pairs):
    obj = dict(pairs)
    if len(obj)!=len(pairs):raise ValueError("Duplicate credential field")
    return obj


def load(path):
    parent = parent_directory(path)
    try:
        fd = os.open(path.name,os.O_RDONLY|os.O_NONBLOCK|os.O_NOFOLLOW,dir_fd=parent)
    finally:
        os.close(parent)
    with os.fdopen(fd,"rb") as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid!=os.geteuid() or info.st_mode & 0o077 or info.st_size>MAX_BYTES:
            raise ValueError("A private regular credential file is required")
        data = stream.read(MAX_BYTES+1)
        if len(data)>MAX_BYTES:raise ValueError("Oversized credential file")
    return json.loads(data.decode("utf-8"),object_pairs_hook=unique)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    commands=p.add_subparsers(dest="action",required=True)
    create=commands.add_parser("prepare",help="Create a new owner-only file and print the registration intent")
    create.add_argument("file",type=Path)
    create.add_argument("--scope",required=True,choices=SCOPES)
    create.add_argument("--label",required=True)
    create.add_argument("--ttl-seconds",type=int,required=True)
    create.add_argument("--replaces",metavar="OLD_UUID")
    for name in ("request","withdraw"):
        commands.add_parser(name,help="Print the original registration or withdrawal intent").add_argument("file",type=Path)
    a=p.parse_args()
    if a.action=="prepare":
        record=dict(version=1,credential=".".join([SCOPES[a.scope][0],str(uuid.uuid4()),secrets.token_hex(32)]),
                    label=a.label,ttl_seconds=a.ttl_seconds,scope=a.scope,replaces=a.replaces)
        public=intent(record)
        store(a.file,record)
    else:
        public=intent(load(a.file),a.action=="withdraw")
    print(json.dumps(public,ensure_ascii=False))


if __name__=="__main__":
    try:main()
    except (ValueError,TypeError,KeyError,OSError,UnicodeError):
        sys.exit("Credential preparation failed. Check file ownership, format, scope and destination.")
