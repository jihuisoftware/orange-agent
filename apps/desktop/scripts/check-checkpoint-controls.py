#!/usr/bin/env python3.12
"""Check the Flutter UI negative paths and the native macOS window with a declared protocol fixture."""
from pathlib import Path
import subprocess
from environment import APP,tool_environment

def main():
    env,tools=tool_environment()
    subprocess.run([tools['flutter'],'--suppress-analytics','pub','get','--offline','--enforce-lockfile'],cwd=APP,env=env,check=True)
    cases=[
        (['test/run_checkpoint_panel_test.dart','test/checkpoint_history_panel_test.dart','test/checkpoint_fork_panel_test.dart','test/local_summary_test.dart'],'All tests passed!'),
        (['-d','macos','integration_test/checkpoint_protocol_test.dart'],'MACOS_CHECKPOINT_PROTOCOL controls=true native_bridge=true fixture_model_calls=2')
    ]
    for args,marker in cases:
        result=subprocess.run([tools['flutter'],'--suppress-analytics','test','--no-pub','--reporter','expanded',*args],
                              cwd=APP,env=env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,timeout=850)
        print(result.stdout,flush=True);result.check_returncode()
        if '-d' in args and 'FORK_FAMILY_WINDOW reviewedDepth=2 lifetime=8 occupied=4 allocatedChild=1' not in result.stdout:raise RuntimeError('Family limits were not reviewed in the native window')
        if '-d' in args and 'CHECKPOINT_FORK_WINDOW historicalSource=true allocatedSteps=4 allocatedCalls=3 childReady=true modelCallsOnCreation=0' not in result.stdout:raise RuntimeError('Native fork creation was not observed')
        if '-d' in args and 'CHECKPOINT_HISTORY_WINDOW anchoredPages=2 originalReceipt=true readOnly=true' not in result.stdout:raise RuntimeError('Historical receipt was not verified in the native panel')
        if marker not in result.stdout or 'All tests passed!' not in result.stdout:raise RuntimeError('Missing checkpoint control evidence')
    print('PASS desktop checkpoint controls and native window with a local protocol fixture')
if __name__=='__main__':main()
