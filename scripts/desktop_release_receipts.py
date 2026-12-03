"""Keep one authenticated build receipt for each source / archive pair, including identical outputs across sources."""
import json
import os
from pathlib import Path
import re
import tempfile


def publish(directory, record):
    commit=record["source"];digest=record["sha256"]
    if not re.fullmatch("[0-9a-f]{40}",commit) or not re.fullmatch("[0-9a-f]{64}",digest):
        raise ValueError("Invalid release identifiers")
    name="orange-desktop-macos-arm64-"+digest[:16]+".tar.gz"
    if record["archive"]!=name or record["clean_builds"]!=2:raise ValueError("Unverified desktop package identity")
    data=(json.dumps(record,indent=2)+"\n").encode()
    indexed=directory/"by-source"/commit
    indexed.mkdir(parents=True,exist_ok=True)
    filename=Path(name).with_suffix(".json").name
    with tempfile.NamedTemporaryFile(dir=directory,delete=False) as stream:
        tmp=Path(stream.name)
        try:
            stream.write(data);stream.flush();os.fsync(stream.fileno())
            try:os.link(tmp,indexed/filename)
            except FileExistsError:
                existing=indexed/filename
                if existing.is_symlink() or json.loads(existing.read_bytes())!=record:
                    raise ValueError("Conflicting immutable desktop release receipt")
            os.replace(tmp,directory/filename)
        finally:tmp.unlink(missing_ok=True)


def verified_variants(directory,source,exact=None):
    if not re.fullmatch("[a-f0-9]{40}",source):raise ValueError("Invalid release source")
    paths=[exact] if exact is not None else [p for folder in (directory/"by-source"/source,directory) for p in sorted(folder.glob("*.tar.json"))]
    variants={}
    for path in paths:
        entry=json.loads(path.read_bytes())
        if entry["source"]!=source:continue
        digest=entry["sha256"]
        if not re.fullmatch("[a-f0-9]{64}",digest):raise ValueError("Invalid release artifact digest")
        if digest in variants and variants[digest][1]!=entry:raise ValueError("Conflicting receipts for the same source and artifact")
        variants.setdefault(digest,(path,entry))
    if not variants:raise ValueError("No verified receipt for the requested source")
    return [variants[key] for key in sorted(variants)]


def for_source(directory,source,exact=None):
    entries=verified_variants(directory,source,exact)
    if len(entries)!=1:raise ValueError("A unique verified receipt for the requested source is required")
    return entries[0][1]
