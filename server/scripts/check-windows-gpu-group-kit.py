#!/usr/bin/env python3.12
"""Validate the actual Windows distribution and its packaged PowerShell diagnostics on the available host."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import zipfile

ROOT=Path(__file__).resolve().parents[1]
def sha(path):
    with path.open("rb") as f:return hashlib.file_digest(f,"sha256").hexdigest()
def main():
    p=argparse.ArgumentParser();p.add_argument("--powershell",type=Path,required=True);p.add_argument("--receipt",type=Path);args=p.parse_args()
    source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    dest=ROOT/".local/windows-worker-distributions"
    if args.receipt:record=json.loads(args.receipt.read_bytes())
    else:
        records=[json.loads(v.read_bytes()) for v in dest.glob("*.json")]
        record,=[r for r in records if r.get("source")==source and r.get("identical_archives")==2]
    assert record["source"]==source and record["identical_archives"]==2 and record["target"]=="x86_64-pc-windows-gnullvm"
    archive=dest/record["archive"];assert archive.name==record["archive"] and sha(archive)==record["sha256"]
    with tempfile.TemporaryDirectory(prefix="orange-windows-gpu-") as raw:
        base=Path(raw);pkg=base/"package";pkg.mkdir()
        with zipfile.ZipFile(archive) as z:
            assert z.testzip() is None
            prefix="orange-worker/"
            manifest=json.loads(z.read(prefix+"manifest.json"))
            assert manifest["source"]==source and manifest["windows_runtime_verified"] is False and manifest["gpu_group_execution_certified"] is False
            members=[k for k in manifest["sha256"] if k.startswith("gpu-groups/")]
            assert len(members)==3
            for member in ["Test-WorkerInventory.ps1",*members]:
                assert Path(member).as_posix()==member and ".." not in Path(member).parts
                data=z.read(prefix+member);assert hashlib.sha256(data).hexdigest()==manifest["sha256"][member]
                out=pkg/member;out.parent.mkdir(parents=True,exist_ok=True);out.write_bytes(data)
            (pkg/"manifest.json").write_bytes(z.read(prefix+"manifest.json"))
            runtime=set(manifest["bundled_runtime_imports"])
            assert runtime<={"libunwind.dll"}
            for key in ["bin/orange-worker.exe",*["bin/"+name for name in sorted(runtime)]]:
                data=z.read(prefix+key);assert data[:2]==b"MZ" and hashlib.sha256(data).hexdigest()==manifest["sha256"][key]
        env=dict(os.environ,POWERSHELL_TELEMETRY_OPTOUT="1",POWERSHELL_UPDATECHECK="Off",XDG_CONFIG_HOME=str(base),XDG_CACHE_HOME=str(base))
        shell=[args.powershell.resolve(strict=True),"-NoProfile","-NonInteractive","-File"]
        entry=pkg/"Test-WorkerInventory.ps1"
        result=json.loads(subprocess.check_output([*shell,entry,"-CheckGroupFiles"],env=env))
        assert result["source"]==source and not result["windows_runtime_verified"] and not result["group_execution_certified"]
        assert result["verified_contracts"]=={m:manifest["sha256"][m] for m in members}
        pure=json.loads(subprocess.check_output([*shell,ROOT/"scripts/test-worker-group-inputs.ps1","-Preflight",entry,"-Directory",base],env=env))
        assert pure["invalid_cases"]==8 and pure["preserved_input"] and pure["member_counts"]==[2,4]
        consumer=json.loads(subprocess.check_output([*shell,entry,"-Mode","Consume"],env=env))
        assert consumer["mode"]=="consume" and not consumer["local_worker_required"]
        copied=pkg/members[0];copied.write_bytes(copied.read_bytes()+b" ")
        rejected=subprocess.run([*shell,entry,"-CheckGroupFiles"],env=env,capture_output=True,text=True)
        assert rejected.returncode!=0 and "Group contract SHA-256 mismatch" in rejected.stderr
    print(json.dumps(dict(source=source,archive=archive.name,sha256=record["sha256"],identical_archives=2,packaged_contracts=3,
                          data_tampering_rejected=True,input_boundary=pure,windows_runtime_verified=False,physical_gpu_certified=False)),flush=True)
if __name__=="__main__":main()
