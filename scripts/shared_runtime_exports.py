"""Retain a content-addressed shared Runtime archive only after two independent source exports agree."""
import hashlib
import json
import os
import subprocess
import sys

def verified_exports(root,commit,scratch,retained):
    hashes=[]
    for attempt in (1,2):
        source=scratch/f"source-{attempt}.tar.gz"
        raw=subprocess.check_output([sys.executable,"scripts/export-shared-runtime.py","--commit",commit,"--output",source],cwd=root,text=True)
        info=json.loads(raw[raw.rindex("\n{")+1:] if "\n{" in raw else raw)
        with source.open("rb") as stream:digest=hashlib.file_digest(stream,"sha256").hexdigest()
        if digest!=info["sha256"] or info["origin_commit"]!=commit:raise ValueError("Shared source provenance mismatch")
        hashes.append(digest)
    if hashes[0]!=hashes[1]:raise ValueError("Independent source exports differ")
    target=retained/("orange-shared-runtime-"+hashes[0][:16]+".tar.gz")
    try:os.link(scratch/"source-1.tar.gz",target)
    except FileExistsError:
        with target.open("rb") as stream:
            if hashlib.file_digest(stream,"sha256").hexdigest()!=hashes[0]:raise ValueError("Previously retained source differs")
    return target,hashes[0]
