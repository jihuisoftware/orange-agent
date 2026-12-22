#!/usr/bin/env python3.12
"""Upgrade genuinely over-limit and revoked v38 fork families with the previous executable."""
import concurrent.futures
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import tarfile
import tempfile
import time
from journal_schema import inspect_closed_journal

ROOT=Path(__file__).resolve().parents[1]
PRIOR="7190d1cfc63c73fb9257ff92588c7f9ef052ab8b"

def main():
    os.umask(0o077)
    build=runpy.run_path(str(ROOT/"scripts/check-skill-journal-upgrade.py"))["build"]
    with tempfile.TemporaryDirectory(prefix="fork-v38-") as scratch:
        base=Path(scratch);old_src=base/"old-src";old_src.mkdir()
        archive=base/"old.tar";subprocess.run(["git","archive","--format=tar","-o",archive,PRIOR],cwd=ROOT,check=True)
        with tarfile.open(archive) as bundle:bundle.extractall(old_src,filter="data")
        old=base/"prior";new=base/"after";build(ROOT,new);build(old_src,old)
        state=base/"state";state.mkdir();ws=base/"workspace";ws.mkdir()
        db=state/"journal.sqlite";path=state/"client.json"
        profile=dict(owner="owner",run_id="root-a",policy="plain",environment="unset",model_version="offline",max_steps=40,
                    max_invocations=30,max_output_tokens=64,deadline_unix=int(time.time())+1200)
        config=dict(run=profile,grant_id="family",workspace=str(ws),journal=str(db),private_roots=[str(state)],
                    model_socket=str(state/"unused.sock"),model_key_file=str(state/"unused.key"),context_tokens=4096,prompt="New independent instruction")
        def call(exe,op,*args,run="root-a",body=None,denial=None,database=None):
            cfg={**config,"journal":str(database or db),"run":{**profile,"run_id":run}}
            if not run.startswith("root-"):cfg["run"].update(max_steps=2,max_invocations=2)
            path.write_text(json.dumps(cfg))
            proc=subprocess.run([exe,path,op,*args],env={"PATH":os.defpath},input=json.dumps(body) if body else None,capture_output=True,text=True)
            if denial:
                assert proc.returncode!=0 and denial in proc.stderr,(op,proc.stderr[:200]);return None
            proc.check_returncode();return json.loads(proc.stdout)
        profile["environment"]=call(old,"grant-info")["environment"]
        def branch_origin(root):
            assert call(old,"start",run=root)["phase"]=="ready"
            cp=call(old,"checkpoint-save","cp-"+root,run=root)
            ref={k:cp[k] for k in ("checkpoint_id","record_hash")}
            return dict(schema_version=1,parent_run=root,source=ref,expected_head=ref)
        first=branch_origin("root-a");call(old,"fork",run="existing",body=first)
        call(old,"cancel");call(old,"cancel")
        large=branch_origin("root-large")
        for i in range(9):assert call(old,"fork",run=f"legacy-{i}",body=large)["phase"]=="ready"
        def read(sql,source=db):
            with inspect_closed_journal(source) as conn:return conn.execute(sql).fetchall()
        assert read("PRAGMA user_version")==[(38,)] and read("SELECT active FROM runs WHERE run_id='existing'")==[(1,)]
        with sqlite3.connect(db) as c:
            c.execute("INSERT INTO runtime_invocations(invocation,run_id,ordinal,request,request_digest,state,epoch,fencing,attempt) SELECT 'pending','legacy-0',1,'{}',?,'dispatched',epoch,1,1 FROM runtime_host",[large["source"]["record_hash"]])
        epoch=read("SELECT epoch FROM runtime_host")
        call(new,"fork-family",run="root-large",denial="UnsupportedVersion")
        assert read("SELECT epoch FROM runtime_host")==epoch
        clone=state/"broken.sqlite"
        with sqlite3.connect(db) as src,sqlite3.connect(clone) as dst:
            src.backup(dst);dst.execute("CREATE TABLE runtime_fork_quarantines(legacy TEXT)");dst.execute("INSERT INTO runtime_fork_quarantines VALUES('retained')")
        call(new,"status",run="root-large",database=clone,denial="runtime_fork_quarantines")
        assert read("PRAGMA user_version",clone)==[(38,)] and read("SELECT * FROM runtime_fork_quarantines",clone)==[("retained",)]
        assert read("SELECT count(*) FROM sqlite_schema WHERE name='runtime_fork_positions'",clone)==[(0,)]
        call(new,"status",run="root-large")
        current_schema=json.loads((ROOT/"config/journal-schema.json").read_bytes())["user_version"]
        assert read("PRAGMA user_version")==[(current_schema,)]
        family=call(new,"fork-family",run="root-large")
        assert family==dict(schema_version=1,root_run="root-large",depth=0,children=9,occupied=1,quarantined=True,maximum_depth=2,maximum_children=8,maximum_occupied=4,remaining_steps=22,remaining_invocations=12),family
        old_cancels=read("SELECT seq,kind FROM events WHERE run_id='root-a' AND kind='run.cancelled' ORDER BY seq")
        assert len(old_cancels)==2
        call(new,"cancel",run="root-a");call(new,"cancel",run="root-a")
        assert read("SELECT seq,kind FROM events WHERE run_id='root-a' AND kind='run.cancelled' ORDER BY seq")==old_cancels
        sealed=read("SELECT seq,kind FROM events WHERE run_id='existing' ORDER BY seq")
        call(new,"cancel",run="existing")
        assert read("SELECT seq,kind FROM events WHERE run_id='existing' ORDER BY seq")==sealed
        assert call(new,"show",run="existing")["phase"]=="cancelled"
        assert read("SELECT count(*) FROM runtime_fork_fences")==[(10,)] and read("SELECT count(*) FROM runtime_forks")==[(10,)]
        assert read("SELECT state FROM runtime_invocations WHERE invocation='pending'")==[("unknown",)]
        call(new,"fork",run="another",body=large,denial="Quarantined")
        call(old,"status",run="root-large",denial="UnsupportedVersion")
        assert read("SELECT count(*) FROM runtime_invocations")==[(1,)]
        race=state/"race.sqlite"
        assert call(new,"start",run="root-race",database=race)["phase"]=="ready"
        point=call(new,"checkpoint-save","race-point",run="root-race",database=race)
        ref={k:point[k] for k in ("checkpoint_id","record_hash")}
        anchor=dict(schema_version=1,parent_run="root-race",source=ref,expected_head=ref)
        for index in range(3):call(new,"fork",run=f"seed-{index}",body=anchor,database=race)
        def submit(child):
            local=state/(child+".json")
            local.write_text(json.dumps({**config,"journal":str(race),"run":{**profile,"run_id":child,"max_steps":2,"max_invocations":2}}))
            return subprocess.run([new,local,"fork"],input=json.dumps(anchor),env={"PATH":os.defpath},capture_output=True,text=True)
        candidates=["racing-a","racing-b"]
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:outcomes=list(pool.map(submit,candidates))
        wins=[child for child,res in zip(candidates,outcomes) if res.returncode==0];assert len(wins)==1
        for child,res in zip(candidates,outcomes):
            if child in wins:assert call(new,"fork",run=child,body=anchor,database=race)["run_id"]==child
            else:
                assert "Busy" in res.stderr or "Concurrent" in res.stderr,res.stderr
                call(new,"fork",run=child,body=anchor,database=race,denial="Concurrent")
        raced=call(new,"fork-family",run="root-race",database=race)
        assert raced["children"]==raced["occupied"]==4 and raced["remaining_steps"]==32 and raced["remaining_invocations"]==22
        print(json.dumps(dict(prior=PRIOR,schema_before=38,schema_after=current_schema,old_revocation_propagated=True,legacy_quarantine=True,
                              original_forks=10,unknown_occupied=1,rollback_preserved=True,old_host_refused=True,concurrent_slot_winners=1,winning_retry_idempotent=True,legacy_duplicate_cancels_retained=2,new_duplicate_cancels=0)))
if __name__=="__main__":main()
