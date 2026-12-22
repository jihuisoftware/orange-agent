#!/usr/bin/env python3.12
"""Exercise a real private local workspace and SQLite consent lifecycle using old and current executables."""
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
PRIOR="52b96ddd6753a3145d4fbb4d5b26cc1624ed95c2"
def main():
    parser=argparse.ArgumentParser();parser.add_argument("--current-cli",type=Path);args=parser.parse_args()
    os.umask(0o077)
    build=runpy.run_path(str(ROOT/"scripts/check-skill-journal-upgrade.py"))["build"]
    with tempfile.TemporaryDirectory(prefix="consent-v39-") as scratch:
        base=Path(scratch);old_src=base/"old-src";old_src.mkdir()
        archive=base/"old.tar";subprocess.run(["git","archive","--format=tar","-o",archive,PRIOR],cwd=ROOT,check=True)
        with tarfile.open(archive) as bundle:bundle.extractall(old_src,filter="data")
        old=base/"prior";new=args.current_cli.resolve(strict=True) if args.current_cli else base/"after"
        if not args.current_cli:build(ROOT,new)
        build(old_src,old)
        state=base/"journal";workspace=base/"workspace";state.mkdir();workspace.mkdir()
        path=state/"config.json";db=state/"journal.sqlite"
        cfg=dict(run=dict(owner="local-owner",run_id="previous",environment="pending",policy="read-policy",model_version="local-summary",
                 max_steps=3,max_invocations=2,max_output_tokens=64,deadline_unix=int(time.time())+900),
                 workspace=str(workspace),grant_id="initial-grant",journal=str(db),private_roots=[str(state)],
                 prompt="Original private run.",model_socket=str(state/"unused.sock"),model_key_file=str(state/"unused.key"),context_tokens=4096)
        def call(exe,op,*arguments,body=None,denial=None,change=None):
            path.write_text(json.dumps({**cfg,**(change or {})}))
            p=subprocess.run([exe,path,op,*arguments],cwd=state,env={"PATH":os.defpath},input=json.dumps(body) if body is not None else None,capture_output=True,text=True)
            if denial:
                assert p.returncode!=0 and denial in p.stderr,(op,p.stderr[:180]);return None
            p.check_returncode();return json.loads(p.stdout)
        def facts(query,file=db):
            with inspect_closed_journal(file) as conn:return conn.execute(query).fetchall()
        cfg["run"]["environment"]=call(old,"grant-info")["environment"]
        original=call(old,"start");assert facts("PRAGMA user_version")==[(39,)]
        previous=facts("SELECT config_digest,messages FROM runtime_runs WHERE run_id='previous'")
        clone=state/"broken.sqlite"
        with sqlite3.connect(db) as source,sqlite3.connect(clone) as c:
            source.backup(c);c.execute("CREATE TABLE local_schedule_inputs(preserve TEXT)");c.execute("INSERT INTO local_schedule_inputs VALUES('untouched')")
        call(new,"status",change={"journal":str(clone)},denial="local_schedule_inputs")
        assert facts("PRAGMA user_version",clone)==[(39,)] and facts("SELECT * FROM local_schedule_inputs",clone)==[("untouched",)]
        assert facts("SELECT count(*) FROM sqlite_schema WHERE name='local_schedule_consents'",clone)==[(0,)]
        assert call(new,"status")["phase"]==original["phase"] and previous==facts("SELECT config_digest,messages FROM runtime_runs WHERE run_id='previous'")
        current=json.loads((ROOT/"config/journal-schema.json").read_bytes())["user_version"]
        assert facts("PRAGMA user_version")==[(current,)] and facts("SELECT count(*) FROM local_schedule_consents")==[(0,)]
        call(old,"status",denial="UnsupportedVersion")
        w=call(new,"workspace-consent","choose-workspace")
        cfg.update(grant_id=w["workspace_id"]);cfg["run"]["environment"]=w["environment"]
        pin=next(v["pin"] for v in call(new,"skills") if v["pin"]["id"]=="orange.text-summary")
        cfg["skill"]=pin;activation=call(new,"enable-skill","0")["revision"]
        uid=lambda:str(uuid.uuid4())
        schedule,grant=uid(),uid()
        data=dict(schedule_id=schedule,grant_id=grant,workspace_id=w["workspace_id"],workspace_revision=w["revision"],
            template=pin,template_revision=str(activation),model_version="local-summary",
            rule=dict(time_zone="asia/tokyo",weekdays=list(range(1,8)),first_minute=0,last_minute=1439,every_minutes=15),
            instruction="Only the authorized local summary.",per_run_limit="0",daily_limit="0")
        first=call(new,"schedule-consent",body=data)
        assert first["state"]=="granted" and first["revision"]=="1" and first["current"]
        assert int(first["expires_unix"])-int(first["authorized_unix"])==30*86400 and call(new,"schedule-consent",body=data)==first
        for changes in [{"daily_limit":"1"},{"ttl_days":91},{"template_revision":1},{"allow_network":True}]:
            path.write_text(json.dumps(cfg))
            bad=subprocess.run([new,path,"schedule-consent"],input=json.dumps({**data,**changes}),capture_output=True,text=True)
            assert bad.returncode and not bad.stdout
        call(new,"schedule-consent-status",schedule,grant,change={"run":{**cfg["run"],"owner":"foreign-owner"}},denial="Forbidden")
        call(new,"schedule-consent-preview",schedule,grant,"3",change={"run":{**cfg["run"],"model_version":"another-model"}},denial="Forbidden")
        read=call(new,"schedule-consent-preview",schedule,grant,"3");assert read["time_zone"]=="Asia/Tokyo" and len(read["upcoming"])==3
        assert data["instruction"] not in json.dumps(read) and data["instruction"] not in json.dumps(first)
        next_id=uid();replacement={**data,"grant_id":next_id,"previous_grant_id":grant,"instruction":"Second approved input","ttl_days":1}
        assert call(new,"schedule-consent",body=replacement)["revision"]=="2"
        assert call(new,"schedule-consent-withdraw",schedule,grant)["state"]=="replaced"
        assert facts("SELECT instruction FROM local_schedule_inputs")==[(replacement["instruction"],)]
        stopped=call(new,"schedule-consent-withdraw",schedule,next_id)
        assert stopped["state"]=="owner_withdrawn" and call(new,"schedule-consent",body=replacement)==stopped
        assert facts("SELECT count(*) FROM local_schedule_inputs")==[(0,)]
        call(new,"schedule-consent-preview",schedule,next_id,"3",denial="Forbidden")
        assert facts("SELECT (SELECT count(*) FROM runs),(SELECT count(*) FROM runtime_invocations),(SELECT count(*) FROM operations)")==[(1,0,0)]
        print(json.dumps(dict(prior_source=PRIOR,schema_before=39,schema_after=current,existing_run_preserved=True,rollback_preserved=True,
            original_30_days=True,normalized_slots=3,real_workspace_bound=True,cross_scope_rejected=True,superseded_input_removed=True,
            withdrawn_input_removed=True,original_retry_restored_no_input=True,added_runs=0,model_calls=0,tool_effects=0)),flush=True)
if __name__=="__main__":main()
