#!/usr/bin/env python3.12
"""Preserve v40 consent without activating it; refuse old hosts after a real v41 migration."""
import argparse
import json
import os
from pathlib import Path
import runpy
import sqlite3
import subprocess
import tarfile
import tempfile
import time
import uuid
from journal_schema import inspect_closed_journal
ROOT=Path(__file__).resolve().parents[1]
PRIOR="6e3dc41a1b112589c98daea2e1147408dae67aa3"

def main():
    cli=argparse.ArgumentParser();cli.add_argument("--current-cli",type=Path);args=cli.parse_args()
    os.umask(0o077);build=runpy.run_path(str(ROOT/"scripts/check-skill-journal-upgrade.py"))["build"]
    with tempfile.TemporaryDirectory(prefix="occurrence-v40-") as temp:
        base=Path(temp);old_src=base/"prior";old_src.mkdir();archive=base/"old.tar"
        subprocess.run(["git","archive","--format=tar","-o",archive,PRIOR],cwd=ROOT,check=True)
        with tarfile.open(archive) as tar:tar.extractall(old_src,filter="data")
        old=base/"before";new=args.current_cli.resolve(strict=True) if args.current_cli else base/"after"
        if not args.current_cli:build(ROOT,new)
        build(old_src,old)
        state=base/"state";ws=base/"ws";state.mkdir();ws.mkdir()
        db=state/"journal.sqlite";path=state/"config.json"
        cfg=dict(run=dict(owner="clock-owner",run_id="initial",policy="local-read",environment="pending",model_version="offline",max_steps=2,max_invocations=2,
                          max_output_tokens=64,deadline_unix=int(time.time())+1200),
                 grant_id="inert",workspace=str(ws),journal=str(db),private_roots=[str(state)],model_socket=str(state/"absent.sock"),
                 model_key_file=str(state/"unused.key"),context_tokens=4096,prompt="Previously approved text")
        def call(bin,op,*params,body=None,error=None,file=db):
            path.write_text(json.dumps({**cfg,"journal":str(file)}))
            c=subprocess.run([bin,path,op,*params],input=json.dumps(body) if body else None,env={"PATH":os.defpath},capture_output=True,text=True)
            if error:assert c.returncode and error in c.stderr,(op,c.stderr[:150]);return None
            c.check_returncode();return json.loads(c.stdout)
        def facts(sql,file=db):
            with inspect_closed_journal(file) as conn:return conn.execute(sql).fetchall()
        cfg["run"]["environment"]=call(old,"grant-info")["environment"]
        w=call(old,"workspace-consent","selected");cfg["grant_id"]=w["workspace_id"];cfg["run"]["environment"]=w["environment"]
        pin=next(x["pin"] for x in call(old,"skills") if x["pin"]["id"]=="orange.text-summary");cfg["skill"]=pin
        rev=call(old,"enable-skill","0")["revision"]
        s,g,a=[str(uuid.uuid4()) for _ in range(3)]
        req=dict(schedule_id=s,grant_id=g,workspace_id=w["workspace_id"],workspace_revision=w["revision"],template=pin,template_revision=str(rev),
            model_version="offline",rule=dict(weekdays=[1,3,5],time_zone="UTC",first_minute=480,last_minute=600,every_minutes=15),instruction="Original consent",
            per_run_limit="0",daily_limit="0")
        original=call(old,"schedule-consent",body=req);assert original["state"]=="granted"
        assert facts("PRAGMA user_version")==[(40,)]
        clone=state/"interrupted.sqlite"
        with sqlite3.connect(db) as src,sqlite3.connect(clone) as dst:
            src.backup(dst);dst.execute("CREATE TABLE local_schedule_occurrences(legacy TEXT)");dst.execute("INSERT INTO local_schedule_occurrences VALUES('original')")
        original_epoch=facts("SELECT epoch FROM runtime_host",clone)
        call(new,"schedule-consent-status",s,g,file=clone,error="local_schedule_occurrences")
        assert facts("PRAGMA user_version",clone)==[(40,)] and facts("SELECT * FROM local_schedule_occurrences",clone)==[("original",)]
        assert facts("SELECT count(*) FROM sqlite_schema WHERE name='local_schedule_activations'",clone)==[(0,)] and facts("SELECT epoch FROM runtime_host",clone)==original_epoch
        assert call(new,"schedule-consent-status",s,g)==original
        target=json.loads((ROOT/"config/journal-schema.json").read_bytes())["user_version"]
        assert facts("PRAGMA user_version")==[(target,)]
        epoch=facts("SELECT epoch FROM runtime_host")
        restored,=call(new,"schedule-list")
        assert restored["grant_id"]==g and restored["activation_id"] is None and "instruction" not in restored
        call(new,"schedule-latest",s,a,error="Forbidden")
        assert facts("SELECT epoch FROM runtime_host")==epoch
        assert facts("SELECT (SELECT count(*) FROM local_schedule_activations),(SELECT count(*) FROM local_schedule_occurrences),(SELECT count(*) FROM runs)")==[(0,0,0)]
        call(old,"schedule-consent-status",s,g,error="UnsupportedVersion")
        assert call(new,"schedule-consent-withdraw",s,g)["state"]=="owner_withdrawn"
        assert facts("SELECT count(*) FROM local_schedule_inputs")==[(0,)] and call(new,"schedule-list")==[]
        print(json.dumps(dict(old_source=PRIOR,schema_before=40,schema_after=target,previous_consent_preserved=True,automatic_activations=0,automatic_runs=0,
            readonly_lookup_preserved_epoch=True,rolled_back=True,restored_inactive_inventory=True,old_host_refused=True,original_withdrawal_scrubbed=True)),flush=True)
if __name__=="__main__":main()
