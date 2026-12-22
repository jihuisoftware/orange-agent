"""Verify actual v42 named runs and v43 input receipt semantics using separately compiled CLIs."""
from contextlib import closing
import json
import sqlite3

def exercise(old,new,state,cfg,run,query,db,schema_after):
    def host(binary,cmd,code=None,config=None):
        p=run(binary,"host-request",input_data={"schema_version":1,"command":cmd},cfg_in=config)
        result=json.loads(p.stdout)["result"]
        if code:assert p.returncode and result=={"type":"error","code":code},(cmd,result)
        else:p.check_returncode()
        return result
    def facts(path):
        return (query(path,"PRAGMA user_version"),query(path,"SELECT epoch FROM runtime_host"),query(path,"SELECT count(*) FROM events"))
    ref=dict(thread_id="thread:live-42",run_id=cfg["run"]["run_id"])
    host(old,dict(type="create_thread",thread_id=ref["thread_id"]))
    host(old,dict(type="start_run",target=ref,instruction="original v42 goal"))
    before=facts(db)
    assert before[0]==[(42,)]
    assert host(new,dict(type="locate_run",run_id=ref["run_id"]))["target"]==ref
    host(new,dict(type="run_control",target=ref),code="unsupported_version")
    queue=dict(type="queue_input",target=ref,input_id="first",text="private changed instruction")
    host(new,{**queue,"target":{**ref,"thread_id":"thread:foreign"}},code="forbidden")
    assert facts(db)==before
    copy=state/"interrupted-input.sqlite";copy.touch(mode=0o600,exist_ok=False)
    with closing(sqlite3.connect(db)) as src,closing(sqlite3.connect(copy)) as dest,dest:
        src.backup(dest);dest.execute("CREATE TABLE agent_run_inputs(previous INTEGER)");dest.execute("INSERT INTO agent_run_inputs VALUES(17)")
    damaged=facts(copy)
    host(new,queue,code="storage_unavailable",config={**cfg,"journal":str(copy)})
    assert facts(copy)==damaged and query(copy,"SELECT previous FROM agent_run_inputs")==[(17,)]
    assert query(copy,"SELECT count(*) FROM sqlite_schema WHERE name='agent_input_host'")==[(0,)]
    receipt=host(new,queue)["receipt"]
    assert receipt["state"]=="queued" and receipt["input_id"]=="first" and "private" not in json.dumps(receipt)
    assert host(new,queue)["receipt"]==receipt
    after=facts(db)
    assert after[0]==[(schema_after,)] and query(db,"SELECT count(*) FROM events WHERE kind='input.queued'")==[(1,)]
    host(new,{**queue,"text":"different"},code="conflict")
    host(new,{**queue,"text":"界"*2731},code="invalid_request")
    snap=host(new,dict(type="run_control",target=ref))["snapshot"]
    assert snap["queued_inputs"]==1 and snap["model_invocations"]==snap["committed_model_responses"]==0
    assert snap["phase"]=="ready" and snap["stop_reason"] is None and facts(db)==after
    host(old,dict(type="status",target=ref),code="unsupported_version")
    assert facts(db)==after
    assert host(new,dict(type="cancel_run",target=ref))["phase"]=="cancelled"
    discarded=host(new,dict(type="input_status",target=ref,input_id="first"))["receipt"]
    assert discarded["state"]=="discarded" and discarded["terminal_phase"]=="cancelled" and discarded["invocation_id"] is None
    assert query(db,"SELECT count(body) FROM agent_run_inputs")==[(0,)]
    closed=facts(db);host(new,{**queue,"input_id":"different"},code="run_closed")
    assert facts(db)==closed
    return dict(schema_before=42,schema_after=schema_after,authorized_legacy_named_run=True,rollback=True,unchanged_epoch_on_conflict=True,
                old_reader_refused=True,discarded_scrubbed=1,duplicate_queue_events=0,model_calls=0)

def history(old,new,cfg,run,query,db):
    def host(exe,cmd,deny=None):
        p=run(exe,"host-request",input_data={"schema_version":1,"command":cmd})
        ans=json.loads(p.stdout)["result"]
        if deny:assert ans=={"type":"error","code":deny} and p.returncode
        else:p.check_returncode()
        return ans
    target=dict(thread_id="thread:source-43",run_id=cfg["run"]["run_id"])
    host(old,dict(type="create_thread",thread_id=target["thread_id"]))
    host(old,dict(type="start_run",target=target,instruction="initial request"))
    def submit(name):host(old,dict(type="queue_input",target=target,input_id=name,text="hidden history body"))
    for name in ("one","two","three"):submit(name)
    req=dict(type="input_history",target=target,limit=2)
    host(old,req,"invalid_request")
    epoch=lambda:query(db,"SELECT epoch FROM runtime_host")
    before=epoch();first=host(new,req)["page"]
    assert [r["input_id"] for r in first["receipts"]]==["three","two"] and epoch()==before
    submit("four");before=epoch()
    rest=host(new,{**req,"cursor":first["next"]})["page"]
    assert [r["input_id"] for r in rest["receipts"]]==["one"] and rest["next"] is None and epoch()==before
    host(new,{**req,"cursor":{**first["next"],"before":"missing"}},"invalid_cursor");assert epoch()==before
    host(old,dict(type="cancel_run",target=target));before=epoch()
    full=host(new,{**req,"limit":32})["page"]
    assert len(full["receipts"])==4 and all(r["state"]=="discarded" for r in full["receipts"])
    assert "hidden history body" not in json.dumps(full) and "digest" not in json.dumps(full) and epoch()==before
    assert query(db,"SELECT count(body) FROM agent_run_inputs")==[(0,)] and query(db,"PRAGMA user_version")==[(43,)]
    return dict(schema_before=43,schema_after=43,old_writer_inputs=4,old_reader_refused=True,closed_epoch_preserved=True,
                inserted_between_pages=True,older_page_ids=["one"],discarded_receipts=4,history_bodies=0,model_calls=0)
