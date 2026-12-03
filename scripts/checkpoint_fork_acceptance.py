"""Exercise an independent child and its exact approval using the already running local 0.5B model."""
import sqlite3
import uuid

def verify_fork(invoke, write, path, config, checkpoint, anchor, sentinel, parent_operations):
    origin = {
        "schema_version": 1, "parent_run": config["run"]["run_id"],
        "source": {k: checkpoint[k] for k in ("checkpoint_id","record_hash")},
        "expected_head": anchor,
    }
    child_id=uuid.uuid4().hex
    child = {**config, "run": {**config["run"], "run_id":child_id, "max_steps":4, "max_invocations":3}}
    write(path, child)
    try:
        view=invoke("fork", input_json=origin)
        assert view["phase"]=="ready" and view["steps"]==view["invocations"]==0 and not view["pending"]
        assert invoke("fork",input_json=origin)==view
        pending=invoke("step")
        item,=pending["pending"]
        request=item["request"]
        assert pending["phase"]=="tools_pending" and request["tool"]=="read_file"
        args={k:v for k,v in request["arguments"].items() if v is not None}
        assert args=={"path":"proof.txt"}, "Only an exact unbounded fixture read may be approved"
        assert item["operation_id"] not in parent_operations
        invoke("step",expected_denial="ApprovalRequired")
        invoke("approve",item["operation_id"])
        assert invoke("step")["phase"]=="ready"
        done=invoke("step")
        assert done["phase"]=="completed" and sentinel in done["final_text"]
        assert invoke("fork",input_json=origin)==done
        assert invoke("step")==done
        with sqlite3.connect(config["journal"]) as db:
            db.execute("PRAGMA query_only=ON")
            row=db.execute("SELECT parent_run,source_id,reviewed_head_id,reserved_steps,reserved_invocations FROM runtime_forks WHERE child_run=?",(child_id,)).fetchone()
            assert row==(origin["parent_run"],checkpoint["checkpoint_id"],anchor["checkpoint_id"],4,3)
            assert db.execute("SELECT count(*),sum(result_json IS NOT NULL) FROM operations WHERE run_id=?",(child_id,)).fetchone()==(1,1)
            assert db.execute("SELECT count(*) FROM approvals JOIN operations USING(operation_id) WHERE run_id=?",(child_id,)).fetchone()==(1,)
        # A fresh sibling is admitted before the parent stops. It must never reach the model afterwards.
        second={**config,"run":{**config["run"],"run_id":uuid.uuid4().hex,"max_steps":1,"max_invocations":1}}
        write(path,second);assert invoke("fork",input_json=origin)["phase"]=="ready"
        family=invoke("fork-family")
        assert (family["root_run"],family["depth"],family["children"],family["occupied"])==(origin["parent_run"],1,2,1)
        write(path,config);invoke("cancel")
        write(path,second)
        stopped=invoke("step")
        assert stopped["phase"]=="cancelled" and stopped["invocations"]==0 and not stopped["pending"]
        with sqlite3.connect(config["journal"]) as db:
            db.execute("PRAGMA query_only=ON")
            assert db.execute("SELECT count(*) FROM runtime_invocations WHERE run_id=?",(second["run"]["run_id"],)).fetchone()==(0,)
            assert db.execute("SELECT count(*) FROM runtime_fork_fences").fetchone()==(2,)
            assert db.execute("SELECT count(*) FROM operations WHERE run_id=? AND result_json IS NOT NULL",(child_id,)).fetchone()==(1,)
        def last_event():
            with sqlite3.connect(config["journal"]) as db:
                return db.execute("SELECT max(seq),count(*) FROM events WHERE run_id=?",(second["run"]["run_id"],)).fetchone()
        before_retry=last_event()
        assert invoke("cancel")["phase"]=="cancelled" and invoke("cancel")["phase"]=="cancelled"
        assert last_event()==before_retry
        return dict(child_run=child_id,independent_operation=True,fresh_approval=True,committed_child_reads=1,
                    reopened_without_replay=True,allocated_steps=4,allocated_invocations=3,parent_cancel_blocked_sibling=True,
                    sibling_model_dispatches_after_cancel=0,confirmed_child_result_retained=True,cancellation_receipt_stable=True)
    finally:
        write(path,config)
