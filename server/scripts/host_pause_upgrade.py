"""Actual previous named-Run writer, durable pause and a closed current-format reader."""
from contextlib import closing
import json
import sqlite3

def exercise(old,new,state,cfg,run,query,db,schema_after):
    def host(binary,command,error=None,config=None):
        p=run(binary,"host-request",input_data={"schema_version":1,"command":command},cfg_in=config)
        result=json.loads(p.stdout)["result"]
        if error:assert p.returncode and result==dict(type="error",code=error),(command,result)
        else:p.check_returncode()
        return result
    def facts(path):return query(path,"PRAGMA user_version"),query(path,"SELECT epoch FROM runtime_host"),query(path,"SELECT count(*) FROM events")
    target=dict(thread_id="thread:v44",run_id=cfg["run"]["run_id"])
    key=dict(target=target,pause_id="pause-a")
    hold={"type":"pause_run",**key};resume={**hold,"type":"resume_run"}
    host(old,dict(type="create_thread",thread_id=target["thread_id"]))
    host(old,dict(type="start_run",target=target,instruction="wait for owner"))
    host(old,dict(type="select_tool_view",target=target,expected_revision="0",change_id="text",tools=[]))
    before=facts(db);assert before[0]==[(44,)]
    host(new,dict(type="active_pause",target=target),"unsupported_version")
    assert host(new,dict(type="status",target=target))["phase"]=="ready" and facts(db)==before
    host(new,{**hold,"target":{**target,"thread_id":"thread:other"}},"forbidden")
    assert facts(db)==before
    broken=state/"failed-pause.sqlite";broken.touch(mode=0o600)
    with closing(sqlite3.connect(db)) as source,closing(sqlite3.connect(broken)) as dest,dest:
        source.backup(dest);dest.execute("CREATE TABLE agent_pause_receipts(old_value INTEGER)");dest.execute("INSERT INTO agent_pause_receipts VALUES(8)")
    observed=facts(broken)
    host(new,hold,"storage_unavailable",config={**cfg,"journal":str(broken)})
    assert facts(broken)==observed and query(broken,"SELECT old_value FROM agent_pause_receipts")==[(8,)]
    paused=host(new,hold)["receipt"]
    initial=query(db,"SELECT count(*) FROM events WHERE kind='run.pause_paused'")[0][0]
    assert initial==1 and paused["state"]=="paused" and host(new,hold)["receipt"]==paused
    duplicate=query(db,"SELECT count(*) FROM events WHERE kind='run.pause_paused'")[0][0]-initial
    assert duplicate==0
    current=facts(db)
    assert current[0]==[(schema_after,)] and host(new,dict(type="active_pause",target=target))["receipt"]==paused
    assert host(new,dict(type="run_control",target=target))["snapshot"]["phase"]=="paused"
    host(old,dict(type="status",target=target),"unsupported_version");assert facts(db)==current
    assert host(new,resume)["receipt"]["state"]=="resumed"
    b={**hold,"pause_id":"pause-b"};host(new,b)
    assert host(new,resume)["receipt"]["state"]=="resumed" and host(new,dict(type="active_pause",target=target))["receipt"]["pause_id"]=="pause-b"
    host(new,dict(type="cancel_run",target=target))
    assert host(new,{**b,"type":"pause_status"})["receipt"]["state"]=="ended"
    assert host(new,dict(type="read_tool_view",target=target))["view"]["tools"]==[] and host(new,dict(type="active_pause",target=target))["receipt"] is None
    assert query(db,"SELECT (SELECT count(*) FROM runtime_invocations),(SELECT count(*) FROM operations)")==[(0,0)]
    return dict(schema_before=44,schema_after=schema_after,retained_tool_view=True,old_reader_refused=True,rollback=True,duplicate_pause_events=duplicate,
                stale_resume_released_new_pause=False,closed_epoch_preserved=True,model_calls=0,tool_effects=0)
