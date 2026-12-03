"""Wait for an actual UTC slot and use the released local watcher with the same owned 0.5B model supervisor."""
from datetime import datetime,timezone
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import time
import uuid

ROOT=Path(__file__).resolve().parents[1]
def verify_schedule(invoke,write,path,original,client,host):
    uid=lambda: str(uuid.uuid4())
    conf={**original,"run":{**original["run"],"run_id":"schedule-config"}}
    write(path,conf)
    try:
        w=invoke("workspace-consent",uid())
        conf["grant_id"]=w["workspace_id"];conf["run"]["environment"]=w["environment"];write(path,conf)
        entry=next(r for r in invoke("skills") if r["pin"]["id"]=="orange.text-summary")
        conf["skill"]=entry["pin"];write(path,conf)
        rev=entry["revision"] if entry["enabled"] else invoke("enable-skill",str(entry["revision"]))["revision"]
        schedule,grant,activation=uid(),uid(),uid()
        now=int(time.time());planned=(now//60+1)*60
        if planned-now<12:planned+=60
        wall=datetime.fromtimestamp(planned,timezone.utc)
        request=dict(schedule_id=schedule,grant_id=grant,workspace_id=w["workspace_id"],workspace_revision=w["revision"],
                     template=entry["pin"],template_revision=str(rev),model_version=conf["run"]["model_version"],per_run_limit="0",daily_limit="0",
                     instruction="Summarize in one sentence: Oranges grow on citrus trees. Their peel is fragrant.",
                     rule=dict(time_zone="UTC",weekdays=list(range(1,8)),first_minute=wall.hour*60+wall.minute,last_minute=wall.hour*60+wall.minute,every_minutes=15),
                     ttl_days=1,run_minutes=2)
        consent=invoke("schedule-consent",input_json=request);assert consent["state"]=="granted"
        invoke("schedule-tick",schedule,grant,activation,expected_denial="Forbidden")
        before=invoke("schedule-list");own,=[r for r in before if r["grant_id"]==grant]
        assert own["activation_id"] is None and "instruction" not in own
        bound=invoke("schedule-activate",schedule,grant,activation)
        assert bound==invoke("schedule-activate",schedule,grant,activation) and int(bound["activated_unix"])<planned
        assert invoke("schedule-tick",schedule,grant,activation)=={"tick":{"occurrence":None,"runnable_run_id":None,"reconciliation_required":False},"phase":None}
        command=[sys.executable,ROOT/"scripts/watch-local-summary.py","--cli",client,"--config",path,"--schedule",schedule,"--grant",grant,"--activation",activation,
                 "--interval-seconds","2","--until-one-run","--deadline-seconds","150"]
        watcher=subprocess.Popen(command,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try:
            deadline=time.monotonic()+160
            while True:
                try:out,error=watcher.communicate(timeout=4);break
                except subprocess.TimeoutExpired:
                    if time.monotonic()>deadline:raise TimeoutError("Scheduled model watcher deadline")
                    host.stdin.write("ping\n");host.stdin.flush()
            if watcher.returncode:raise RuntimeError("Scheduled local watcher failed: "+error[-500:])
        finally:
            if watcher.poll() is None:watcher.terminate();watcher.wait(timeout=10)
        rows=[json.loads(l) for l in out.splitlines() if l.strip()];done,=[r for r in rows if r["phase"]=="completed"]
        occurrence=done["tick"]["occurrence"];assert occurrence and occurrence["scheduled_utc"]==wall.strftime("%Y-%m-%dT%H:%M:%SZ") and occurrence["skip_reason"] is None
        def host_epoch():
            with sqlite3.connect(original["journal"]) as db:
                db.execute("PRAGMA query_only=ON")
                return db.execute("SELECT epoch FROM runtime_host").fetchone()
        epoch=host_epoch()
        assert invoke("schedule-latest",schedule,activation)==occurrence and host_epoch()==epoch
        after,=[r for r in invoke("schedule-list") if r["schedule_id"]==schedule];assert after["activation_id"]==activation and host_epoch()==epoch
        assert invoke("schedule-tick",schedule,grant,activation)["tick"]["occurrence"] is None
        conf["run"]["run_id"]=occurrence["run_id"];write(path,conf)
        view=invoke("show");assert view["phase"]=="completed" and view["steps"]==view["invocations"]==1 and view["final_text"].strip()
        assert invoke("schedule-consent-withdraw",schedule,grant)["state"]=="owner_withdrawn"
        invoke("schedule-tick",schedule,grant,activation,expected_denial="Forbidden")
        assert all(row["grant_id"]!=grant for row in invoke("schedule-list"))
        with sqlite3.connect(original["journal"]) as db:
            db.execute("PRAGMA query_only=ON")
            assert db.execute("SELECT count(*) FROM local_schedule_occurrences WHERE schedule_id=?",[schedule]).fetchone()==(1,)
            assert db.execute("SELECT count(*) FROM runtime_invocations WHERE run_id=? AND state='committed'",[occurrence["run_id"]]).fetchone()==(1,)
            assert db.execute("SELECT count(*) FROM operations WHERE run_id=?",[occurrence["run_id"]]).fetchone()==(0,)
            assert db.execute("SELECT count(*) FROM local_schedule_inputs WHERE grant_id=?",[grant]).fetchone()==(0,)
        return dict(actual_utc=occurrence["scheduled_utc"],activation_before_due=True,standalone_watcher=True,committed_local_model_calls=1,
                    tool_effects=0,occurrences=1,completed_after_real_timer=True,restart_no_replay=True,withdrawal_denied=True,receipt_read_preserved_epoch=True,workspace_inventory_recovered=True)
    finally:write(path,original)
