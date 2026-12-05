#!/usr/bin/env python3
"""Reproduce fixed source artifact and test independent consumer integrity rejection."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
ROOT=Path(__file__).resolve().parents[1]
parser=argparse.ArgumentParser();parser.add_argument('--desktop-repo',required=True);args=parser.parse_args()
desktop=Path(args.desktop_repo).resolve();lock=json.loads((desktop/'config/runtime.lock.json').read_text())
# The producer records its verification mode in the archive itself. Authenticate
# the consumer's manifest before using that field to reproduce the exact bytes.
subprocess.run([sys.executable,str(desktop/'scripts/import-runtime.py'),'--verify'],cwd=desktop,check=True)
declared=(desktop/lock['vendor_directory']/'release-manifest.json').read_bytes()
if hashlib.sha256(declared).hexdigest()!=lock['release_manifest_sha256']:
    raise SystemExit('Consumer release manifest differs from the lock')
declaration=json.loads(declared)
mode=declaration['verification']
features=declaration.get('supported_features',{})
if features not in ({},{'orange-protocol':['grpc']}):
    raise SystemExit('Unsupported feature set in shared-runtime inventory')
if mode not in ('actual shared-workspace Rust tests','source integrity and locked dependency subset only'):
    raise SystemExit('Unsupported shared-runtime verification mode')
release=ROOT/'.local/shared-runtime'
release.mkdir(parents=True,exist_ok=True)
with tempfile.TemporaryDirectory(prefix='consumer-check-',dir=release) as directory:
    # A failed historical verification may have retained different bytes at the old output path.
    # Keep that forensic artifact and measure a fresh, isolated export for every qualification.
    output=Path(directory)/('runtime-'+lock['origin_commit']+'.tar.gz')
    command=[sys.executable,str(ROOT/'scripts/export-shared-runtime.py'),'--commit',lock['origin_commit'],'--output',str(output)]
    if mode=='actual shared-workspace Rust tests':
        command.append('--verify')
    subprocess.run(command,cwd=ROOT,check=True)
    if output.stat().st_size!=lock['archive_bytes'] or hashlib.sha256(output.read_bytes()).hexdigest()!=lock['archive_sha256']:
        raise SystemExit('Reproduced source release differs from fixed consumer artifact')
    print(json.dumps({"consumer_commit":subprocess.check_output(["git","rev-parse","HEAD"],cwd=desktop,text=True).strip(),
                      "runtime_commit":lock["origin_commit"],"archive_sha256":lock["archive_sha256"],"archive_bytes":output.stat().st_size}),flush=True)
    isolated=Path(directory);(isolated/'scripts').mkdir();(isolated/'config').mkdir()
    shutil.copyfile(desktop/'scripts/import-runtime.py',isolated/'scripts/import-runtime.py')
    shutil.copyfile(desktop/'config/runtime.lock.json',isolated/'config/runtime.lock.json')
    script=isolated/'scripts/import-runtime.py'
    subprocess.run([sys.executable,str(script),'--archive',str(output)],cwd=isolated,check=True)
    subprocess.run([sys.executable,str(script),'--verify'],cwd=isolated,check=True)
    if mode=='source integrity and locked dependency subset only':
        # Test the actual imported source, outside its immutable inventory and
        # without reusing artifacts from any other checkout of the same crate.
        rustup=shutil.which('rustup') or '/opt/homebrew/opt/rustup/bin/rustup'
        cargo=Path(subprocess.check_output([rustup,'which','--toolchain','stable','cargo'],text=True).strip())
        env=dict(os.environ,PATH=str(cargo.parent)+os.pathsep+os.environ['PATH'],
                 CARGO_TARGET_DIR=str(isolated/'isolated-test-target'),CARGO_NET_OFFLINE='true')
        subprocess.run([cargo,'test','--workspace','--locked','--offline'],cwd=isolated/lock['vendor_directory'],env=env,check=True)
        print('PASS actual shared-workspace Rust tests on byte-identical consumer import',flush=True)
    def rejected(*arguments):
        result=subprocess.run([sys.executable,str(script),*arguments],cwd=isolated,capture_output=True)
        if result.returncode==0:raise SystemExit('Corruption was accepted')
    corrupt=isolated/'corrupt.tar.gz';payload=bytearray(output.read_bytes());payload[len(payload)//2]^=1;corrupt.write_bytes(payload)
    rejected('--archive',str(corrupt))
    source=isolated/lock['vendor_directory']/'crates/domain/src/lib.rs';original=source.read_bytes();source.write_bytes(original+b'\n// altered source\n');rejected('--verify');source.write_bytes(original)
    manifest=isolated/lock['vendor_directory']/'release-manifest.json';original=manifest.read_bytes();manifest.write_bytes(original+b'\n');rejected('--verify');manifest.write_bytes(original)
    subprocess.run([sys.executable,str(script),'--verify'],cwd=isolated,check=True)
subprocess.run([sys.executable,str(desktop/'scripts/import-runtime.py'),'--verify'],cwd=desktop,check=True)
print('PASS reproducible committed-source artifact and isolated import/tamper rejection; consumer verification does not read producer checkout')
