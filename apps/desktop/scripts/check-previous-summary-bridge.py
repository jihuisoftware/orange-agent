#!/usr/bin/env python3.12
"""Check the stable first schedule row and reject a genuine previous native library before opening a host."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import runpy
import subprocess
import tempfile
import tarfile
from desktop_release_receipts import verified_variants
from environment import APP,ROOT,tool_environment

PREVIOUS="4b676649248fdbbcbd29f53c744b8a471961887a"
ROW="apps/desktop/lib/src/rust/api/schedules.dart"
LOCK="config/generated-bridge.lock.json"
def shape(content):
    match=re.search(rb"^class LocalSummaryRow \{.*?^\}",content,re.M|re.S)
    if not match:raise ValueError("Missing original schedule row")
    return match[0]
def prior(name):
    return subprocess.check_output(["git","show",PREVIOUS+":"+name],cwd=ROOT)

def reject_library(library,env,tools):
    result=subprocess.run([tools["flutter"],"test","--no-pub","--reporter","expanded","acceptance/previous_summary_bridge_test.dart"],
        cwd=APP,env={**env,"ORANGE_PREVIOUS_SUMMARY_BRIDGE":str(library.resolve(strict=True))},stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=500)
    print(result.stdout,flush=True);result.check_returncode()
    if "DESKTOP_PREVIOUS_SUMMARY_BRIDGE refusedBeforeHost=true" not in result.stdout or "All tests passed!" not in result.stdout:
        raise ValueError("Missing mixed-library refusal")

def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--prior-store",type=Path,help="Verified desktop archives and receipts for the preceding source")
    cli.add_argument("--build-previous",action="store_true",help="Compile and challenge the immutable original bridge even when no installable old release was qualified")
    args=cli.parse_args()
    old=int(json.loads(prior(LOCK))["content_hash"]);new=int(json.loads((ROOT/LOCK).read_bytes())["content_hash"])
    original=shape(prior(ROW))
    if old==new or original!=shape((ROOT/ROW).read_bytes()):raise ValueError("Incompatible edit to the first row or unchanged library discriminator")
    checks=[];built=None
    if args.build_previous:
        env,tools=tool_environment()
        with tempfile.TemporaryDirectory(prefix="oa-summary-original-") as tmp:
            base=Path(tmp);source=base/"source";source.mkdir()
            vendor=json.loads(prior("config/runtime.lock.json"))["vendor_directory"]
            with tempfile.TemporaryFile() as stream:
                subprocess.run(["git","archive","--format=tar",PREVIOUS,"--","Cargo.toml","Cargo.lock","config","crates/desktop-bridge",vendor],cwd=ROOT,stdout=stream,check=True)
                stream.seek(0)
                with tarfile.open(fileobj=stream) as archive:archive.extractall(source,filter="data")
            target=base/"target"
            subprocess.run([tools["cargo"],"build","--locked","--offline","--target-dir",target,"-p","orange-desktop-bridge"],env=env,cwd=source,check=True)
            library=target/"debug/liborange_desktop_bridge.dylib";reject_library(library,env,tools)
            with library.open("rb") as stream:built=hashlib.file_digest(stream,"sha256").hexdigest()
    if args.prior_store:
        env,tools=tool_environment();store=args.prior_store.resolve(strict=True)
        unpack=runpy.run_path(str(ROOT/"scripts/check-installed-personal-account.py"))["unpack"]
        for proof,selected in verified_variants(store,PREVIOUS):
            with tempfile.TemporaryDirectory(prefix="oa-previous-summary-") as tmp:
                base=Path(tmp)/"installed";record=unpack(ROOT,"desktop",base,proof,store)
                if selected!=record:raise ValueError("Previous desktop archive changed")
                app,=base.glob("*.app")
                subprocess.run(["codesign","--verify","--deep","--strict",app],check=True)
                probe=json.loads(subprocess.check_output([app/"Contents/MacOS/orange_desktop","--verify-installation"],text=True))
                if probe!=record["verification"]["bridge_probe"] or probe["bridge_content_hash"]!=old:
                    raise ValueError("Unrecognized historical native library")
                library=app/"Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge"
                reject_library(library,env,tools)
                checks.append(record["sha256"])
    print(json.dumps(dict(previous=PREVIOUS,original_row_sha256=hashlib.sha256(original).hexdigest(),previous_hash=old,current_hash=new,refused_original_library=built,refused_archives=checks)))
if __name__=="__main__":main()
