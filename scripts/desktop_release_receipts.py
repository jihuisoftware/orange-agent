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


def for_source(directory,source,exact=None):
    if exact is not None:
        entries=[json.loads(exact.read_bytes())]
    else:
        indexed=directory/"by-source"/source
        entries=[json.loads(p.read_bytes()) for folder in (indexed,directory) for p in folder.glob("*.tar.json")]
    matching=[entry for entry in entries if entry["source"]==source]
    if not matching or any(x!=matching[0] for x in matching):
        raise ValueError("A unique verified receipt for the requested source is required")
    return matching[0]
