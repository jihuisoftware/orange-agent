#!/usr/bin/env python3.12
"""Read an earlier v3 broker's real SQLite file through the current executable without changing its state."""
from contextlib import closing
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tarfile
import tempfile

ROOT=Path(__file__).resolve().parents[1]
PRIOR="b005e79bf7e5baf438992d80f6928ba45365f7db"
def main():
    p=argparse.ArgumentParser();p.add_argument("--binary",type=Path);args=p.parse_args()
    if os.name!="posix":raise SystemExit("The closed-file OS-owner reader is Unix-specific")
    env=dict(os.environ,CARGO_NET_OFFLINE="true");cargo=shutil.which("cargo") or "/opt/homebrew/opt/rustup/bin/cargo"
    commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):raise ValueError("Committed receipt source required")
    if args.binary:exe=args.binary.resolve(strict=True)
    else:
        subprocess.run([cargo,"build","--offline","--locked","-p","orange-worker","--bin","orange-worker"],cwd=ROOT,env=env,check=True)
        meta=json.loads(subprocess.check_output([cargo,"metadata","--no-deps","--locked","--offline","--format-version","1"],cwd=ROOT,env=env))
        exe=Path(meta["target_directory"])/"debug/orange-worker"
    with tempfile.TemporaryDirectory(prefix="prior-group-receipt-") as raw:
        tmp=Path(raw).resolve();src=tmp/"source";src.mkdir()
        with tempfile.TemporaryFile() as stream:
            subprocess.run(["git","archive","--format=tar",PRIOR],cwd=ROOT,stdout=stream,check=True);stream.seek(0)
            with tarfile.open(fileobj=stream) as archive:archive.extractall(src,filter="data")
        with (src/"services/worker/src/broker/groups/tests.rs").open("ab") as out:out.write((ROOT/"scripts/fixtures/previous_group_receipt_test.rs").read_bytes())
        owned=tmp/"state";owned.mkdir(mode=0o700);journal=owned/"broker.sqlite"
        def old(phase):
            test="broker::groups::tests::create_prior_group_for_external_receipt_inspection"
            out=subprocess.run([cargo,"test","--offline","--locked","--target-dir",tmp/"isolated-old-target","-p","orange-worker","--lib",test,"--","--exact"],
                cwd=src,env={**env,"ORANGE_TEST_GROUP_RECEIPT_JOURNAL":str(journal),"ORANGE_TEST_GROUP_RECEIPT_PHASE":phase},
                stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
            print(out.stdout,flush=True);out.check_returncode();assert test+" ... ok" in out.stdout and "1 passed; 0 failed" in out.stdout
        def inspect(req):
            c=subprocess.run([exe,"inspect-gpu-group",journal,req],capture_output=True,text=True,timeout=10)
            if c.returncode:raise ValueError("Receipt lookup refused: "+c.stderr[:120])
            return json.loads(c.stdout)
        def facts():
            with closing(sqlite3.connect(journal.as_uri()+"?mode=ro",uri=True)) as db:
                return db.execute("SELECT epoch,(SELECT count(*) FROM broker_events),(SELECT count(*) FROM gpu_group_probe_challenges),(SELECT count(*) FROM gpu_group_probe_receipts), (SELECT sum(generation) FROM slots) FROM broker_meta").fetchone()
        old("initialize");before=facts();result=inspect("wanted");original=result["group"]
        assert result["journal_epoch"]==str(before[0]) and result["recorded_outcome"]=="reserved" and original["cleanup_progress"]=="partial"
        assert [m["confirmed_in_last_round"] for m in original["members"]]==[True,False] and original["cleanup_rounds"]=="1"
        busy=inspect("busy");assert busy["recorded_outcome"]=="busy" and busy["group"] is None and inspect("missing") is None and before==facts()
        old("release");after=facts();final=inspect("wanted");group=final["group"]
        assert group["original_epoch"]==original["original_epoch"] and int(final["journal_epoch"])>int(group["original_epoch"])
        assert group["cleanup_progress"]=="complete" and group["recorded_state"]=="released" and group["cleanup_rounds"]=="2"
        assert [m["original_grant_id"] for m in group["members"]]==[m["original_grant_id"] for m in original["members"]]
        with closing(sqlite3.connect(journal.as_uri()+"?mode=ro",uri=True)) as db:
            later=db.execute("SELECT grant_id FROM grants WHERE profile_id='single' AND state='reserved'").fetchone()[0]
        assert later not in json.dumps(final) and after==facts()
        with exe.open("rb") as stream:binary_sha=hashlib.file_digest(stream,"sha256").hexdigest()
        print(json.dumps(dict(source=commit,prior_writer=PRIOR,binary_sha256=binary_sha,initial_confirmed=1,final_confirmed=2,last_rounds=2,
                              original_grants_retained=True,other_grant_hidden=True,epoch_and_audit_unchanged=True,actual_gpu_used=False)),flush=True)
if __name__=="__main__":main()
