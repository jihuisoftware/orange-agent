"""One hidden, fixed-width QA corpus per pinned matrix; independent sessions see the same files."""
import json
import os
from pathlib import Path
import re
import secrets
import tempfile
import uuid

def load(path):
    p=Path(path)
    if p.is_symlink() or not p.is_file() or p.stat().st_size>1024:raise ValueError("Invalid comparison corpus")
    d=json.loads(p.read_bytes())
    if set(d)!={"proof_nonce","file_codes"} or not re.fullmatch(r"[0-9a-f]{32}",d["proof_nonce"]):raise ValueError("Invalid proof nonce")
    codes=d["file_codes"]
    if set(codes)!={"alpha.txt","beta.txt"} or len(set(codes.values()))!=2 or not all(re.fullmatch(r"ORANGE[0-9A-F]{6}",v) for v in codes.values()):
        raise ValueError("Invalid two-file corpus")
    return d

def fixed(path):
    if not path.exists():
        a=secrets.token_hex(3).upper();b=secrets.token_hex(3).upper()
        while b==a:b=secrets.token_hex(3).upper()
        data=dict(proof_nonce=uuid.uuid4().hex,file_codes={"alpha.txt":"ORANGE"+a,"beta.txt":"ORANGE"+b})
        with tempfile.NamedTemporaryFile(dir=path.parent,mode="w",encoding="utf-8") as tmp:
            tmp.write(json.dumps(data,separators=(",",":")));tmp.flush();os.fsync(tmp.fileno())
            try:os.link(tmp.name,path)
            except FileExistsError:pass
    return load(path)
