#!/usr/bin/env python3.12
"""Verify archived SDK integrity and refuse substituted manifests, omitted packages and mismatched internal identities."""
import argparse
import copy
import io
import json
from pathlib import Path
import shutil
import tarfile
import tempfile
from sdk_release import sha,verify

def expect_error(fn):
    try:fn()
    except ValueError:return
    raise AssertionError("Invalid SDK release accepted")

def main():
    parser=argparse.ArgumentParser();parser.add_argument("--manifest",required=True,type=Path);parser.add_argument("--sha256",required=True)
    args=parser.parse_args();doc=verify(args.manifest,args.sha256);original=args.manifest.parent
    with tempfile.TemporaryDirectory(prefix="sdk-proof-") as tmp:
        tmp=Path(tmp)
        for spec in doc["artifacts"].values():shutil.copyfile(original/spec["filename"],tmp/spec["filename"])
        manifest=tmp/"orange-sdk-release.v1.json";shutil.copyfile(args.manifest,manifest)
        expect_error(lambda:verify(manifest,"0"*64))
        npm=tmp/doc["artifacts"]["typescript"]["filename"]
        raw=npm.read_bytes();altered=bytearray(raw);altered[-1]^=1;npm.write_bytes(altered)
        expect_error(lambda:verify(manifest,args.sha256));npm.write_bytes(raw)
        def malformed(new):
            manifest.write_text(json.dumps(new));expect_error(lambda:verify(manifest,sha(manifest)))
        missing=copy.deepcopy(doc);del missing["artifacts"]["python"];malformed(missing)
        path=copy.deepcopy(doc);path["artifacts"]["typescript"]["filename"]="../package.tgz";malformed(path)
        inner=json.dumps({"name":"@orange-agent/sdk","version":"0.0.0"}).encode()
        with tarfile.open(npm,"w:gz") as bundle:
            entry=tarfile.TarInfo("package/package.json");entry.size=len(inner);bundle.addfile(entry,io.BytesIO(inner))
        wrong=copy.deepcopy(doc);wrong["artifacts"]["typescript"].update(bytes=npm.stat().st_size,sha256=sha(npm));malformed(wrong)
        npm.write_bytes(raw)
        link=tmp/"substitute";npm.rename(link);npm.symlink_to(link)
        shutil.copyfile(args.manifest,manifest)
        expect_error(lambda:verify(manifest,args.sha256))
    print(json.dumps(dict(packages=3,manifest_digest_required=True,altered_bytes_rejected=True,
        incomplete_set_rejected=True,changed_filename_rejected=True,inner_version_checked=True,linked_artifact_rejected=True)))
if __name__=="__main__":main()
