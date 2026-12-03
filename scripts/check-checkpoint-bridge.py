#!/usr/bin/env python3.12
"""Verify the actual native checkpoint commands, with a scoped local transport fixture, from source or an extracted desktop release."""
import argparse
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
from environment import APP,ROOT,tool_environment

def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--installed",action="store_true")
    args=cli.parse_args()
    env,tools=tool_environment()
    subprocess.run([sys.executable,ROOT/"scripts/import-runtime.py","--verify"],cwd=ROOT,check=True)
    subprocess.run([tools["flutter"],"--suppress-analytics","pub","get","--offline","--enforce-lockfile"],cwd=APP,env=env,check=True)
    with tempfile.TemporaryDirectory(prefix="checkpoint-bridge-") as tmp:
        if args.installed:
            base=Path(tmp)/"release";unpack=runpy.run_path(str(ROOT/"scripts/check-installed-personal-account.py"))["unpack"]
            record=unpack(ROOT,"desktop",base)
            app,=base.glob("*.app")
            subprocess.run(["codesign","--verify","--deep","--strict",app],check=True)
            actual=json.loads(subprocess.check_output([app/"Contents/MacOS/orange_desktop","--verify-installation"],text=True))
            assert actual==record["verification"]["bridge_probe"]
            library=app/"Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge"
        else:
            subprocess.run([tools["cargo"],"build","-p","orange-desktop-bridge","--locked","--offline"],cwd=ROOT,env=env,check=True)
            meta=json.loads(subprocess.check_output([tools["cargo"],"metadata","--no-deps","--format-version","1","--locked"],cwd=ROOT,env=env))
            library=Path(meta["target_directory"])/"debug/liborange_desktop_bridge.dylib"
        env=dict(env,ORANGE_CHECKPOINT_BRIDGE=str(library.resolve(strict=True)))
        run=subprocess.run([tools["flutter"],"--suppress-analytics","test","--no-pub","--reporter","expanded","acceptance/installed_checkpoints_test.dart"],
                           cwd=APP,env=env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=400)
        print(run.stdout,flush=True);run.check_returncode()
        assert 'INSTALLED_CHECKPOINT_BRIDGE depth=5 model_protocol_fixture=true committed_read=1 revoked_hidden=true' in run.stdout and "All tests passed!" in run.stdout
        print(json.dumps(dict(checkpoint_bridge="installed" if args.installed else "source",runtime=json.loads((ROOT/"config/runtime.lock.json").read_bytes())["origin_commit"],
                              reopen_after_explicit_access=True,model_calls=2,file_operations=1)),flush=True)
if __name__=="__main__":main()
