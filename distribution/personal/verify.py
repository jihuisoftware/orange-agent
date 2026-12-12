"""Verify contents after verifying the SHA-256 of the outer archive."""
import hashlib
import json
from pathlib import Path
import stat


def unique(pairs):
    row=dict(pairs)
    if len(row)!=len(pairs):
        raise ValueError("Duplicate manifest field")
    return row


def main():
    root=Path(__file__).resolve().parent
    files=set()
    for p in root.rglob("*"):
        if p.is_symlink() or not (p.is_dir() or p.is_file()):
            raise ValueError("Linked or irregular bundle member")
        if p.is_file():
            files.add(p.relative_to(root).as_posix())
    manifest=json.loads((root/"manifest.json").read_bytes(),object_pairs_hook=unique)
    if manifest["profile"]!="personal-macos-arm64-v1" or manifest["schema_version"]!=128:
        raise ValueError("Wrong personal distribution")
    expected=manifest["sha256"]
    if files!=set(expected)|{"manifest.json"}:
        raise ValueError("Unexpected file inventory")
    if {name for name in files if name.startswith("bin/")}!={"bin/orange-user-api","bin/orange-worker","bin/orange-worker-gateway"}:
        raise ValueError("Unexpected service inventory")
    for name,h in expected.items():
        path=root/name
        with path.open("rb") as source:
            if hashlib.file_digest(source,"sha256").hexdigest()!=h:
                raise ValueError("Digest mismatch: "+name)
        if name.startswith("bin/") and not path.stat().st_mode&stat.S_IXUSR:
            raise ValueError("Not executable: "+name)
    if json.loads((root/"licenses/inventory.json").read_bytes())["without_packaged_notice"]:
        raise ValueError("Missing dependency notices")
    print(json.dumps(dict(verified_files=len(expected),source=manifest["native_source"],profile=manifest["profile"])))


if __name__=="__main__":
    main()
