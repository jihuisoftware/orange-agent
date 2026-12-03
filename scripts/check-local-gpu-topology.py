#!/usr/bin/env python3.12
"""Exercise the installed fixed-argument topology probe separately from synthetic matrix tests."""
import argparse
import json
from pathlib import Path
import platform
import shutil
import subprocess

ROOT=Path(__file__).resolve().parents[1]

def probe(exe,*ids):
    result=subprocess.run([exe,"probe-gpu-topology",*ids],capture_output=True,text=True,timeout=35)
    report=json.loads(result.stdout)
    assert set(report)=={"version","status","topology","os","architecture"} and report["version"]==1
    if report["status"]=="observed":
        assert result.returncode==0
        topology=report["topology"]
        cards=topology["cards"];members=[c["uuid"] for c in cards];links=topology["links"]
        assert 1<=len(cards)<=64 and members==sorted(set(members))
        assert all(int(c["total_mib"])>0 for c in cards)
        assert [(edge["first"],edge["second"]) for edge in links]==[(a,b) for a in members for b in members if a<b]
        if ids:assert members==sorted(ids)
    else:
        assert result.returncode==2 and report["topology"] is None and report["status"] in {
            "no_devices_observed","unsupported_platform","driver_tool_unavailable","driver_query_failed","timed_out",
            "probe_cleanup_unconfirmed","invalid_driver_output","topology_changed","requested_devices_unavailable"}
    return report

def main():
    cli=argparse.ArgumentParser(description=__doc__);cli.add_argument("--binary",type=Path);args=cli.parse_args()
    if args.binary:exe=args.binary.resolve(strict=True)
    else:
        cargo=shutil.which("cargo") or "/opt/homebrew/opt/rustup/bin/cargo"
        c=[cargo,"test","--locked","--offline","-p","orange-worker","--lib","gpu_topology::tests"]
        subprocess.run(c,cwd=ROOT,check=True)
        subprocess.run([cargo,"build","--locked","--offline","-p","orange-worker","--bin","orange-worker"],cwd=ROOT,check=True)
        meta=json.loads(subprocess.check_output([cargo,"metadata","--locked","--offline","--no-deps","--format-version","1"],cwd=ROOT))
        exe=Path(meta["target_directory"])/"debug"/("orange-worker.exe" if platform.system()=="Windows" else "orange-worker")
    actual=probe(exe)
    rejected=subprocess.run([exe,"probe-gpu-topology","--tool",str(exe)],capture_output=True,timeout=5)
    assert rejected.returncode!=0 and not rejected.stdout
    if platform.system()=="Darwin":assert actual["status"]=="unsupported_platform"
    subsets=[]
    for count in [2,4]:
        cards=(actual.get("topology") or {}).get("cards",[])
        if len(cards)>=count:
            selected=probe(exe,*[c["uuid"] for c in cards[:count]])
            if selected["status"]!="observed":raise RuntimeError("Physical topology changed or became unavailable during selection")
            subsets.append(dict(members=count,digest=selected["topology"]["topology_sha256"]))
    print(json.dumps(dict(os=actual["os"],architecture=actual["architecture"],actual_driver_status=actual["status"],
        physical_cards=len((actual["topology"] or {}).get("cards",[])),observed_subsets=subsets,caller_executable_refused=True,
        hardware_allocation_tested=False,models_launched=0)),flush=True)
if __name__=="__main__":main()
