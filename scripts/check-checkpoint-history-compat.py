#!/usr/bin/env python3.12
"""Read an original schema-37 receipt through the new CLI and reopen the very same journal with the original host."""
import json
import os
from pathlib import Path
import sqlite3
import runpy
import subprocess
import sys
import tarfile
import tempfile
import time
from journal_schema import inspect_closed_journal

ROOT=Path(__file__).resolve().parents[1]
PRIOR="f17a9099d5380eb40242be954d337d66a47d514d"

def main():
    os.umask(0o077)
    build=runpy.run_path(str(ROOT/"scripts/check-skill-journal-upgrade.py"))["build"]
    with tempfile.TemporaryDirectory(prefix="checkpoint-history-compat-") as tmp:
        base=Path(tmp);old=base/"old";old.mkdir()
        archive=base/"previous.tar"
        subprocess.run(["git","archive","--format=tar","-o",archive,PRIOR],cwd=ROOT,check=True)
        with tarfile.open(archive) as bundle:bundle.extractall(old,filter="data")
        old_cli=base/"before";new_cli=base/"after";build(ROOT,new_cli);build(old,old_cli)
        state=base/"state";state.mkdir();w=base/"workspace";w.mkdir()
        path=state/"config.json";db=state/"journal.sqlite"
        conf=dict(run=dict(owner="history-owner",run_id="history-run",policy="local-history",environment="pending",model_version="offline",max_steps=3,
                          max_invocations=2,max_output_tokens=32,deadline_unix=int(time.time())+600),
                  prompt="Private old journal content.",grant_id="history-grant",workspace=str(w),journal=str(db),private_roots=[str(state)],
                  model_socket=str(state/"unused.sock"),model_key_file=str(state/"unused.key"),context_tokens=4096)
        def cli(exe,*args):
            path.write_text(json.dumps(conf));return json.loads(subprocess.check_output([exe,path,*args],cwd=state,env={"PATH":os.defpath},text=True))
        conf["run"]["environment"]=cli(old_cli,"grant-info")["environment"]
        assert cli(old_cli,"start")["phase"]=="ready"
        original=cli(old_cli,"checkpoint-save","original")
        def facts():
            with inspect_closed_journal(db) as c:
                return (c.execute("PRAGMA user_version").fetchone()[0],
                        c.execute("SELECT count(*) FROM events").fetchone()[0],
                        c.execute("SELECT count(*) FROM runtime_checkpoints").fetchone()[0],
                        c.execute("SELECT count(*) FROM operations").fetchone()[0])
        before=facts();assert before[0]==37 and before[2:]==(1,0)
        assert cli(new_cli,"checkpoint-get","original")==original
        page=cli(new_cli,"checkpoint-history","1")
        assert page["checkpoints"]==[original] and page["anchor"]["record_hash"]==original["record_hash"] and page["next_cursor"] is None
        assert cli(old_cli,"checkpoint-verify","original")==original and facts()==before
        # Preserve a real outstanding invocation until the execution host itself reopens.
        with sqlite3.connect(db) as c:
            epoch=c.execute("SELECT epoch FROM runtime_host").fetchone()[0]
            c.execute("INSERT INTO runtime_invocations(invocation,run_id,ordinal,request,request_digest,state,epoch,fencing,attempt) VALUES(?,?,?,?,?,'dispatched',?,1,1)",
                      ("interrupted","history-run",1,"{}",original["record_hash"],epoch))
        def pending():
            with inspect_closed_journal(db) as c:
                return c.execute("SELECT h.epoch,i.state,(SELECT count(*) FROM runtime_model_observations) FROM runtime_host h CROSS JOIN runtime_invocations i WHERE h.singleton=1 AND i.invocation='interrupted'").fetchone()
        assert cli(new_cli,"checkpoint-get","original")==original
        assert cli(new_cli,"checkpoint-history","1")==page
        assert pending()==(epoch,"dispatched",0)
        cli(old_cli,"show")
        assert pending()==(epoch+1,"unknown",1)
        cli(old_cli,"cancel")
        denied=subprocess.run([new_cli,path,"checkpoint-get","original"],env={"PATH":os.defpath},capture_output=True,text=True)
        assert denied.returncode!=0 and "Forbidden" in denied.stderr
        print(json.dumps(dict(prior_source=PRIOR,journal_schema=37,historical_receipt_preserved=True,read_epoch_unchanged=True,pending_dispatch_preserved=True,execution_host_reconciled=True,new_operation_rows=0,old_host_reopened=True,revocation_denied=True)))
if __name__=="__main__":main()
