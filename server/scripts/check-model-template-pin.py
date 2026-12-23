#!/usr/bin/env python3.12
"""Verify the pinned GGUF chat template without instantiating an inference engine."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import struct
import tempfile

ROOT=Path(__file__).resolve().parents[1]
WIDTH={0:1,1:1,2:2,3:2,4:4,5:4,6:4,7:1,10:8,11:8,12:8}
MAX_METADATA_BYTES=64*1024*1024

def template(stream,size):
    end=min(size,MAX_METADATA_BYTES)
    def move(n,consume=False):
        if n<0 or n>end-stream.tell():raise ValueError("GGUF metadata is truncated or too large")
        if not consume:
            stream.seek(n,1);return None
        data=stream.read(n)
        if len(data)!=n:raise ValueError("Truncated GGUF field")
        return data
    def u32():return struct.unpack("<I",move(4,True))[0]
    def u64():return struct.unpack("<Q",move(8,True))[0]
    if move(4,True)!=b"GGUF" or u32()!=3:raise ValueError("Expected little-endian GGUF v3")
    u64();entries=u64()
    if entries>16384:raise ValueError("Excessive metadata")
    keys=set();found=None;scanned_strings=0
    for _ in range(entries):
        n=u64()
        if not 1<=n<=1024:raise ValueError("Invalid metadata key")
        key=move(n,True).decode("utf-8")
        if key in keys:raise ValueError("Duplicate metadata")
        keys.add(key);kind=u32()
        if key=="tokenizer.chat_template":
            if kind!=8:raise ValueError("Expected one text template")
            n=u64()
            if not 1<=n<=1048576:raise ValueError("Invalid template length")
            found=move(n,True);found.decode("utf-8")
        elif kind in WIDTH:move(WIDTH[kind])
        elif kind==8:move(u64())
        elif kind==9:
            element=u32();count=u64()
            if element in WIDTH:move(count*WIDTH[element])
            elif element==8:
                scanned_strings+=count
                if scanned_strings>2_000_000:raise ValueError("Excessive string array")
                for _ in range(count):move(u64())
            else:raise ValueError("Unsupported GGUF array element")
        else:raise ValueError("Unknown GGUF type")
    if found is None:raise ValueError("Missing template")
    return found

def verify(path):
    manifest=json.loads((ROOT.parent/"core/model-runtime/model-manifests/qwen-local-test-v1.json").read_bytes());asset,=manifest["artifacts"]
    pin=json.loads((ROOT.parent/"core/model-runtime/capability-pins/qwen-local-test-v1.json").read_bytes())
    flags=os.O_RDONLY|getattr(os,"O_NOFOLLOW",0)|getattr(os,"O_NONBLOCK",0)
    if path.is_symlink():raise ValueError("Expected a regular pinned asset")
    with os.fdopen(os.open(path,flags),"rb") as f:
        before=os.fstat(f.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_size!=asset["bytes"]:raise ValueError("Unexpected asset")
        digest=hashlib.file_digest(f,"sha256").hexdigest()
        if digest!=asset["sha256"] or digest!=pin["artifact_sha256"]:raise ValueError("Wrong asset")
        f.seek(0);data=template(f,before.st_size)
        after=os.fstat(f.fileno())
        if (before.st_size,before.st_mtime_ns,before.st_ctime_ns)!=(after.st_size,after.st_mtime_ns,after.st_ctime_ns):raise ValueError("Asset changed during verification")
        if len(data)!=pin["utf8_bytes"] or hashlib.sha256(data).hexdigest()!=pin["template_sha256"]:raise ValueError("Template pin differs")
    return pin

def main():
    p=argparse.ArgumentParser();p.add_argument("--model",required=True,type=Path);a=p.parse_args()
    pin=verify(a.model)
    def string(s):return struct.pack("<Q",len(s))+s
    k=string(b"tokenizer.chat_template");good=k+struct.pack("<I",8)+string(b"text")
    def doc(count,body):return b"GGUF"+struct.pack("<IQQ",3,0,count)+body
    fixtures=[doc(2,good+good),doc(1,k+struct.pack("<I",4)+b"xxxx"),doc(1,k+struct.pack("<IQ",8,2**62)),doc(1,good[:-1]),doc(0,b""),doc(1,string(b"tokens")+struct.pack("<IIQ",9,8,2**62))]
    with tempfile.TemporaryFile() as f:
        for raw in fixtures:
            f.seek(0);f.truncate();f.write(raw);f.seek(0)
            try:template(f,len(raw))
            except ValueError:pass
            else:raise AssertionError("Invalid metadata accepted")
    print(json.dumps(dict(model_sha256=pin["artifact_sha256"],metadata_key=pin["metadata_key"],template_sha256=pin["template_sha256"],
                          template_bytes=pin["utf8_bytes"],invalid_metadata_cases=len(fixtures),inference_engines_started=0)))
if __name__=="__main__":main()
