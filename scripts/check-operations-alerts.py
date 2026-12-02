#!/usr/bin/env python3.12
"""Exercise the shipped Prometheus alert rules with the digest-pinned upstream evaluator."""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CASES = [
    ("OrangeWorkerLeaseUncertain", "orange_platform_expired_attempt_leases", 2, "worker-operations", "scheduling", "warning", "worker-lease"),
    ("OrangeWorkerLeaseUncertain", "orange_platform_unknown_attempts", 2, "worker-operations", "scheduling", "warning", "worker-lease"),
    ("OrangeReconciliationOpen", "orange_platform_unresolved_reconciliation_cases", 5, "ledger-operations", "reconciliation", "warning", "reconciliation"),
    ("OrangeCheckoutBacklog", "orange_platform_due_checkout_events", 5, "payment-operations", "checkout", "warning", "checkout"),
    ("OrangeControlObserverDown", "up", 1, "platform-operations", "control-database", "critical", "observer"),
]


def checked_tools(archive, destination, programs):
    lock = json.loads((ROOT / "config/operations-prometheus.lock.json").read_bytes())
    machine = {"aarch64":"arm64","x86_64":"amd64"}.get(platform.machine(),platform.machine())
    record = lock["platforms"][platform.system().lower()+"-"+machine]
    with archive.open("rb") as stream:
        if archive.stat().st_size != record["bytes"] or hashlib.file_digest(stream,"sha256").hexdigest() != record["sha256"]:
            raise ValueError("Prometheus archive differs from the platform lock")
        stream.seek(0)
        with tarfile.open(fileobj=stream,mode="r:gz") as bundle:
            for program in programs:
                member = bundle.getmember(record["file"].removesuffix(".tar.gz")+"/"+program)
                if not member.isreg():raise ValueError("Expected a regular executable")
                with bundle.extractfile(member) as src,(destination/program).open("xb") as out:
                    shutil.copyfileobj(src,out)
                (destination/program).chmod(0o700)
    return record


def vectors(case):
    name,metric,minutes,role,module,severity,anchor = case
    labels = {"job":"orange-admin-operations","instance":"local-admin","owner":role,"module":module,"severity":severity}
    firing = {"exp_labels":labels,"exp_annotations":{"runbook":"docs/operations/alert-response.md#"+anchor}}
    active,healthy = ("0","1") if metric=="up" else ("1","0")
    def series(job):
        return metric+'{job="'+job+'",instance="local-admin"}'
    checks = [{"eval_time":f"{t}m","alertname":name,"exp_alerts":result}
              for t,result in [(minutes-1,[]),(minutes,[firing]),(minutes+1,[])]]
    return {"name":metric,"interval":"1m","input_series":[
        {"series":series("orange-admin-operations"),"values":" ".join([active]*(minutes+1)+[healthy])},
        {"series":series("different-job"),"values":" ".join([active]*(minutes+2))}],
        "alert_rule_test":checks}


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tool-archive",type=Path)
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument("--live",action="store_true")
    mode.add_argument("--incident-sources",action="store_true")
    parser.add_argument("--environment",type=Path,default=ROOT/".local")
    parser.add_argument("--bin-directory",type=Path,help="Source-built API binaries for development verification")
    parser.add_argument("--installed",type=Path,help="Verified orange-platform installation directory")
    args=parser.parse_args()
    if args.installed and args.bin_directory:parser.error("Choose installed package or source-built binaries")
    release=(args.installed or ROOT).resolve(strict=True)
    monitoring=release/"monitoring" if args.installed else ROOT/"distribution/platform/monitoring"
    with tempfile.TemporaryDirectory(prefix="orange-alert-rules-") as directory:
        tmp=Path(directory)
        tools=("promtool","prometheus") if args.live or args.incident_sources else ("promtool",)
        tool_archive=args.tool_archive or args.environment/"operations-prometheus"/"upstream.tar.gz"
        lock=checked_tools(tool_archive,tmp,tools)
        for name in ("prometheus.local.yml","operations.rules.yml"):shutil.copy2(monitoring/name,tmp/name)
        runbook=(release/"docs/operations/alert-response.md").read_text()
        for *_,anchor in CASES:
            if runbook.count(f'<a id="{anchor}"></a>')!=1:raise ValueError("Missing runbook anchor "+anchor)
        tests={"rule_files":["operations.rules.yml"],"evaluation_interval":"1m","tests":[vectors(case) for case in CASES]}
        (tmp/"test.yml").write_text(json.dumps(tests))
        for action in (["check","config","prometheus.local.yml"],["check","rules","operations.rules.yml"],["test","rules","test.yml"]):
            subprocess.run([tmp/"promtool",*action],cwd=tmp,check=True,timeout=60)
        if args.incident_sources:
            from operations_incident_sources import run
            api_dir=release/"bin" if args.installed else args.bin_directory
            run(tmp/"prometheus",monitoring,api_dir,args.environment.resolve(strict=True))
        if args.live:
            cmd=[sys.executable,ROOT/"scripts/check-api-readiness.py","--operations","--environment",args.environment.resolve(),
                 "--prometheus",tmp/"prometheus","--monitoring",monitoring]
            if args.installed:cmd.extend(["--bin-directory",release/"bin"])
            if args.bin_directory:cmd.extend(["--bin-directory",args.bin_directory.resolve(strict=True)])
            subprocess.run(cmd,cwd=ROOT,check=True,timeout=740)
        print(json.dumps({"promtool_sha256_archive":lock["sha256"],"tested_rules":4,"independent_inputs":5,
                          "expected_evaluations":15,"checked_runbook_anchors":4,"external_notifications":False}))


if __name__=="__main__":main()
