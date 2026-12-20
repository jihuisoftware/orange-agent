#!/usr/bin/env python3
"""Regenerate paired bindings and reject accidental private Host exports."""
import json
import subprocess
import sys
from environment import ROOT,APP,tool_environment
from bridge_surface import bridge_manifest, verify_surface, verify_codec_change
subprocess.run([sys.executable,str(ROOT/'scripts/import-runtime.py'),'--verify'],check=True)
subprocess.run([sys.executable,'-B',str(ROOT/'scripts/network-source.py')],check=True)
environment,tools=tool_environment(generators=True)
subprocess.run([str(tools['frb']),'generate','--stop-on-error'],cwd=APP,env=environment,check=True)
subprocess.run([str(tools['cargo']),'fmt','-p','orange-desktop-bridge'],cwd=ROOT,env=environment,check=True)
contract=json.loads((ROOT/'config/bridge-tools.lock.json').read_text())
verify_surface(ROOT,APP,contract)
manifest=bridge_manifest(ROOT,APP,contract)
destination=ROOT/'config/generated-bridge.lock.json'
if destination.exists():verify_codec_change(json.loads(destination.read_bytes()),manifest)
destination.write_text(json.dumps(manifest,indent=2)+'\n')
print('PASS reviewed DTO/command surface and paired Rust/Dart generation hash')
