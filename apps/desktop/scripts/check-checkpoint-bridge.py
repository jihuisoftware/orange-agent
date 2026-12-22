#!/usr/bin/env python3.12
"""Check original operations through the actual bridge with a declared local protocol fixture."""
import argparse
import json
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
from desktop_release_receipts import verified_variants
from environment import APP,ROOT,tool_environment

def exercise(tools,env,library):
    test_env=dict(env,ORANGE_CHECKPOINT_BRIDGE=str(library.resolve(strict=True)))
    out=subprocess.run([tools["flutter"],"--suppress-analytics","test","--no-pub","--reporter","expanded","acceptance/installed_checkpoints_test.dart"],
                       cwd=APP,env=test_env,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,timeout=400)
    print(out.stdout,flush=True);out.check_returncode()
    assert "INSTALLED_RUN_CONTROL exactPauseResumed=true emptyNextView=true modelCalls=0" in out.stdout
    assert "INSTALLED_RUN_INPUT duplicateQueuedOnce=true cancelledDiscarded=true historyTextAbsent=true" in out.stdout
    assert "INSTALLED_AGENT_KERNEL versionRejected=true namedRun=true staleSessionDenied=true crossThreadDenied=true cancelledModelCalls=0" in out.stdout
    assert "FORK_CANCEL_RETRY_BRIDGE originalReason=true siblingReady=true modelCallsOnRetry=0" in out.stdout
    assert "FORK_FAMILY_BRIDGE depthRejected=true parentCancelled=true reopenedChildDispatches=0 retainedChildren=2" in out.stdout
    assert "DESKTOP_SCHEDULE_BRIDGE emptyInventory=true staleWorkspaceDenied=true unmanagedModelDenied=true runs=0" in out.stdout
    assert "CHECKPOINT_FORK_BRIDGE childReady=true originalRetry=true staleHeadDenied=true sourceRevocationDenied=true" in out.stdout
    assert "CHECKPOINT_HISTORY_BRIDGE superseded_save_recovered=true anchored_page=true unauthorized_history_denied=true" in out.stdout
    assert "INSTALLED_CHECKPOINT_BRIDGE depth=5 model_protocol_fixture=true committed_read=1 revoked_hidden=true" in out.stdout and "All tests passed!" in out.stdout

def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--installed",action="store_true")
    args=cli.parse_args()
    env,tools=tool_environment()
    subprocess.run([sys.executable,ROOT/"scripts/import-runtime.py","--verify"],cwd=ROOT,check=True)
    subprocess.run([tools["flutter"],"--suppress-analytics","pub","get","--offline","--enforce-lockfile"],cwd=APP,env=env,check=True)
    archives=[]
    if args.installed:
        unpack=runpy.run_path(str(ROOT/"scripts/check-installed-personal-account.py"))["unpack"]
        source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip();directory=ROOT/".local/desktop-distributions"
        for proof,selected in verified_variants(directory,source):
            with tempfile.TemporaryDirectory(prefix="checkpoint-bridge-") as tmp:
                base=Path(tmp)/"release";record=unpack(ROOT,"desktop",base,proof,directory)
                if selected!=record:raise ValueError("Archive selection changed")
                app,=base.glob("*.app")
                subprocess.run(["codesign","--verify","--deep","--strict",app],check=True)
                actual=json.loads(subprocess.check_output([app/"Contents/MacOS/orange_desktop","--verify-installation"],text=True))
                assert actual==record["verification"]["bridge_probe"]
                exercise(tools,env,app/"Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge")
                archives.append(record["sha256"])
    else:
        subprocess.run([tools["cargo"],"build","-p","orange-desktop-bridge","--locked","--offline"],cwd=ROOT,env=env,check=True)
        meta=json.loads(subprocess.check_output([tools["cargo"],"metadata","--no-deps","--format-version","1","--locked"],cwd=ROOT,env=env))
        exercise(tools,env,Path(meta["target_directory"])/"debug/liborange_desktop_bridge.dylib")
    print(json.dumps(dict(checkpoint_bridge="installed" if args.installed else "source",runtime=json.loads((ROOT/"config/runtime.lock.json").read_bytes())["origin_commit"],
                          reopen_after_explicit_access=True,model_calls=2,file_operations=1,verified_archives=archives)),flush=True)
if __name__=="__main__":main()
