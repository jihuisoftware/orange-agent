#!/usr/bin/env python3.12
"""Check both pinned upstream references, the budget denial and committed E03 results in the actual local cases."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

ROOT=Path(__file__).resolve().parents[1]

def run(script,args):
    child=subprocess.run([sys.executable,ROOT/"scripts"/script,*args],cwd=ROOT,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
    print(child.stdout,flush=True)
    lines=child.stdout.strip().splitlines()
    if child.returncode==77:
        result=json.loads(lines[-1])
        if result.get("disposition")!="skip_insufficient_model_memory" or result.get("model_launched") is not False:
            raise RuntimeError("Unverified model skip")
        print(json.dumps(result),flush=True);raise SystemExit(77)
    child.check_returncode()
    return json.loads(lines[-1])

def main():
    parser=argparse.ArgumentParser()
    parser.add_argument("--rig-source",required=True,type=Path)
    parser.add_argument("--codex-archive",required=True,type=Path)
    parser.add_argument("--model-runtime",required=True,type=Path)
    a=parser.parse_args()
    lock=json.loads((ROOT/"config/reference-kernel-profiles.lock.json").read_bytes())
    version=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):raise ValueError("Clean comparison checkout required")
    budget=subprocess.run(["cargo","test","--locked","--offline","-p","orange-agent-runtime","--lib","engine::tests::persisted_budget_does_not_reset_on_restart","--","--exact"],cwd=ROOT,check=True,capture_output=True,text=True)
    print(budget.stdout,flush=True)
    assert "persisted_budget_does_not_reset_on_restart ... ok" in budget.stdout and "1 passed; 0 failed" in budget.stdout
    rig=run("check-rig-kernel-reference.py",["--rig-source",a.rig_source.resolve(strict=True),"--model-runtime",a.model_runtime.resolve(strict=True)])
    assert rig["server"]==version and rig["reference"]==lock["rig"]["commit"] and rig["reference_lock_sha256"]==lock["rig"]["cargo_lock_sha256"]
    assert rig["live_host_verified"] and rig["negative_cases"]==5 and rig["rig_dispatched_tools"]==0
    args=["--archive",a.codex_archive.resolve(strict=True)]
    broad=run("check-codex-kernel-reference.py",[*args,"--profile","read-only"])
    narrow=run("check-codex-kernel-reference.py",[*args,"--profile","single-tool"])
    live=run("check-codex-kernel-reference.py",[*args,"--live-model-runtime",a.model_runtime.resolve(strict=True)])
    for result in (broad,narrow,live):
        assert result["server"]==version and result["reference_exe_sha256"]==lock["codex"]["executable_sha256"]
        assert result["artifact_sri"]==lock["codex"]["sri"] and result["oci_image"]==lock["codex"]["oci_image"] and result["network"]=="none"
    for denied in (broad["observed"],narrow["observed"]):
        assert denied["denied_before_model"] and denied["provider_requests"]==1 and denied["model_invocations"]==denied["executed_tools"]==0
    assert len(broad["observed"]["extra_tools"])>1 and narrow["observed"]["extra_tools"]==["request_user_input"]
    actual=live["observed"];host=actual["host_protocol"];sidecar=host["codex_sidecar"]
    assert actual["model_sha256"]=="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db" and actual["passed"] and actual["model_stopped"]
    assert host["actual_model_commits"]==sidecar["provider_requests"]==2 and host["approved_operations"]==sidecar["reviewed_tool_calls"]==1
    assert host["cross_thread_approval_effects"]==host["cancelled_thread_model_calls"]==0
    assert sidecar["reference_workspace_unchanged"] and not sidecar["orange_workspace_mounted"]
    assert sidecar["final_text_matched"] and host["readonly_epoch_preserved"] and actual["reopen_no_replay"]
    print(json.dumps(dict(server=version,upstream_lock_sha256=hashlib.sha256((ROOT/"config/reference-kernel-profiles.lock.json").read_bytes()).hexdigest(),
                          rig=rig,codex=dict(release_commit=lock["codex"]["release_commit"],executable=live["reference_exe_sha256"],
                          original_catalogue=broad["observed"]["catalogue"],limited_catalogue=narrow["observed"]["catalogue"],denied_model_calls=0,live=host),
                          real_model=actual["model_sha256"],verified_test_profiles=2,production_sidecar_enabled=False)),flush=True)
if __name__=="__main__":main()
