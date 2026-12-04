#!/usr/bin/env python3.12
"""Exercise collective SQLite arbitration, actual v2/v3 format compatibility and the installed GPU verification boundary."""
import argparse
import hashlib
from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tarfile
import tempfile
from check_gpu_requirements import check_local_admission

ROOT=Path(__file__).resolve().parents[1]
PRIOR="be642ee27d1e69fa3a2f37c5c95fcf745f719ddd"

def compat(cargo,env,temp):
    current=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):raise ValueError("Commit the exact broker sources first")
    exe=[];binary_hashes={}
    for role,commit in [("old",PRIOR),("new",current)]:
        src=temp/role;src.mkdir()
        with tempfile.TemporaryFile() as stream:
            subprocess.run(["git","archive","--format=tar",commit],cwd=ROOT,stdout=stream,check=True);stream.seek(0)
            with tarfile.open(fileobj=stream) as archive:archive.extractall(src,filter="data")
        driver=src/"services/worker/examples/broker-format-fixture.rs";driver.parent.mkdir(parents=True,exist_ok=True)
        shutil.copy2(ROOT/"scripts/fixtures/broker_v2_client.rs",driver)
        # Cargo package cache keys may coincide between two extracted workspaces sharing the same version.
        # The compatibility trial requires an independently compiled executable per Git object.
        build=temp/(role+"-format-target")
        subprocess.run([cargo,"build","--locked","--offline","--target-dir",build,"-p","orange-worker","--example","broker-format-fixture"],cwd=src,env=env,check=True)
        binary=temp/(role+"-fixture");shutil.copy2(build/"debug/examples"/("broker-format-fixture.exe" if os.name=="nt" else "broker-format-fixture"),binary);exe.append(binary)
        with binary.open("rb") as stream:binary_hashes[role]=hashlib.file_digest(stream,"sha256").hexdigest()
        print(json.dumps(dict(driver_role=role,source=commit,driver_sha256=binary_hashes[role])),flush=True)
    assert binary_hashes["old"]!=binary_hashes["new"],"Two genuinely distinct schema clients required"
    directory=temp/"private";directory.mkdir(mode=0o700);db=directory/"journal.sqlite"
    def call(binary,journal,op,ok=True):
        c=subprocess.run([binary,journal,op],capture_output=True,text=True,timeout=15)
        if not ok:
            assert c.returncode!=0,(binary.name,op,c.stdout[:500]);return c.stderr
        c.check_returncode();return json.loads(c.stdout)
    def one(journal,sql):
        with closing(sqlite3.connect(journal.as_uri()+"?mode=ro",uri=True)) as c:return c.execute(sql).fetchone()[0]
    original=call(exe[0],db,"populate")["grant"];assert one(db,"PRAGMA user_version")==2
    native=directory/"independent-v3.sqlite"
    call(exe[1],native,"inspect");assert one(native,"PRAGMA user_version")==3
    sabotaged=directory/"interrupted.sqlite"
    sabotaged.touch(mode=0o600,exist_ok=False)
    with closing(sqlite3.connect(db)) as old,closing(sqlite3.connect(sabotaged)) as bad,bad:
        old.backup(bad);bad.execute("CREATE TABLE gpu_group_members(legacy INTEGER)");bad.execute("INSERT INTO gpu_group_members VALUES(7)")
    original_epoch=one(sabotaged,"SELECT epoch FROM broker_meta")
    if os.name=="posix":
        sabotaged.chmod(0o644)
        refused=call(exe[1],sabotaged,"inspect",False)
        assert "StoragePolicy" in refused,refused
        sabotaged.chmod(0o600)
    if os.name=="posix":
        assert all((f.stat().st_mode&0o077)==0 for f in directory.glob("interrupted.sqlite*")), "closed private SQLite files required"
    failure=call(exe[1],sabotaged,"inspect",False)
    assert "gpu_group_members" in failure,failure
    assert one(sabotaged,"PRAGMA user_version")==2 and one(sabotaged,"SELECT epoch FROM broker_meta")==original_epoch and one(sabotaged,"SELECT legacy FROM gpu_group_members")==7
    assert one(sabotaged,"SELECT count(*) FROM sqlite_schema WHERE name='gpu_group_reservations'")==0
    current_slot=call(exe[1],db,"inspect");assert current_slot["state"]=="reconciling" and current_slot["grant"]==original
    assert current_slot["broker_epoch"]>original["broker_epoch"] and one(db,"PRAGMA user_version")==3
    assert one(db,"SELECT count(*) FROM gpu_group_reservations")==0 and one(db,"SELECT count(*) FROM broker_commands WHERE request_id='prior-local-reserve'")==1
    assert "StoragePolicy" in call(exe[0],db,"inspect",False)
    return dict(prior=PRIOR,current=current,driver_sha256=binary_hashes,old_version=2,new_version=3,original_grant_intact=True,prior_command_count=1,created_groups=0,
                original_binary_refused_newer=True,nonprivate_copy_rejected=(os.name=="posix"),migration_rollback=True)

def main():
    p=argparse.ArgumentParser();p.add_argument("--binary",type=Path,help="Only verify the installed operator program")
    args=p.parse_args();env=dict(os.environ,CARGO_NET_OFFLINE="true");cargo=shutil.which("cargo") or "/opt/homebrew/opt/rustup/bin/cargo"
    if not args.binary:
        subprocess.run([cargo,"test","--locked","--offline","-p","orange-worker","--lib","broker::groups"],cwd=ROOT,env=env,check=True)
        with tempfile.TemporaryDirectory(prefix="broker-compatibility-") as raw:print(json.dumps(compat(cargo,env,Path(raw))),flush=True)
        subprocess.run([cargo,"build","--locked","--offline","-p","orange-worker","--bin","orange-worker"],cwd=ROOT,env=env,check=True)
        meta=json.loads(subprocess.check_output([cargo,"metadata","--locked","--offline","--format-version","1","--no-deps"],cwd=ROOT,env=env))
        exe=Path(meta["target_directory"])/"debug"/("orange-worker.exe" if os.name=="nt" else "orange-worker")
    else:exe=args.binary.resolve(strict=True)
    print(json.dumps(check_local_admission(exe)),flush=True)
if __name__=="__main__":main()
