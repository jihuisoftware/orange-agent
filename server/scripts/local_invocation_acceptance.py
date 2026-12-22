"""Real primary, continuation, summary, memory suggestion and title using one local budget."""
from contextlib import closing
import copy
import json
from pathlib import Path
import socket
import sqlite3


def exercise(config, write, invoke, workspace):
    db_path=Path(config["journal"])
    original=copy.deepcopy(config)
    run=config["run"]["run_id"]
    root={"thread_id":"thread:usage","run_id":run}
    def rows(query,params=()):
        with closing(sqlite3.connect(db_path.as_uri()+"?mode=ro",uri=True)) as db:
            return db.execute(query,params).fetchall()
    def host(kind,**fields):
        return invoke("host-request",input_json={"schema_version":1,"command":{"type":kind,**fields}})["result"]
    def trace(target):
        facts=[]
        for inv, in rows("SELECT invocation FROM runtime_invocations WHERE run_id=? ORDER BY ordinal",(target["run_id"],)):
            first=host("invocation_attribution",target=target,invocation_id=inv)["receipt"]
            assert first==host("invocation_attribution",target=target,invocation_id=inv)["receipt"]
            assert first["root_run"]==run and first["run_id"]==target["run_id"] and first["owner"]==config["run"]["owner"]
            assert first["attempt"]=="1" and first["segment"]=="0" and first["price_version"] is None and first["billing_basis"]=="private_local"
            usage=first["usage"]
            assert usage["aggregation"]=="final_cumulative" and usage["sequence"]=="0" and int(usage["input_tokens"])>0 and int(usage["output_tokens"])>0
            raw,=rows("SELECT body FROM responses WHERE invocation=?",(inv,))[0]
            native=json.loads(raw)["native_usage"]
            assert (int(usage["input_tokens"]),int(usage["output_tokens"]))==(native["input_tokens"],native["output_tokens"])
            facts.append(first)
        return facts
    host("create_thread",thread_id=root["thread_id"])
    route=invoke("local-route")
    host("start_routed_run",target=root,route=route,instruction='Call read_file with exactly {"path":"proof.txt"}. Then summarize the file in one short sentence.')
    host("select_tool_view",target=root,change_id="read",expected_revision="0",tools=["read_file"])
    view=invoke("step")
    op,=view["pending"]
    review=host("review_tool",target=root,operation_id=op["operation_id"])
    assert review["binding"]["tool_name"]=="read_file" and review["arguments"]["path"]=="proof.txt"
    assert all(v is None for k,v in review["arguments"].items() if k!="path")
    host("approve_tool",binding=review["binding"],expires_unix=str(config["run"]["deadline_unix"]))
    assert invoke("step")["phase"]=="ready"
    host("select_tool_view",target=root,change_id="finish",expected_revision="1",tools=[])
    final=invoke("step")
    assert final["phase"]=="completed" and final["final_text"]
    anchor=invoke("checkpoint-save","parent-ready")
    point={k:anchor[k] for k in ("checkpoint_id","record_hash")}
    origin={"schema_version":1,"parent_run":run,"expected_head":point,"source":point}
    facts=trace(root)
    assert [f["purpose"] for f in facts]==["primary","continuation"]
    before=rows("SELECT count(*) FROM operations")[0][0]
    assert before==1
    def admission_state():
        return rows("SELECT epoch,(SELECT count(*) FROM runtime_runs),(SELECT count(*) FROM runtime_invocations),(SELECT count(*) FROM runtime_forks) FROM runtime_host")[0]
    for purpose in ("summary","memory","title"):
        child=copy.deepcopy(original)
        child["run"].update(run_id="aux-"+purpose,max_steps=1,max_invocations=1)
        write(child)
        key={"origin":origin,"purpose":purpose}
        before_start=admission_state()
        invoke("derive",input_json={**key,"origin":{**origin,"schema_version":99}},expected_denial="Invalid")
        invoke("derive",input_json={**key,"unknown_write":True},expected_denial="unknown field")
        other=copy.deepcopy(child)
        other["model_protocol"]="responses" if child["model_protocol"]=="chat_completions" else "chat_completions"
        write(other);invoke("derive",input_json=key,expected_denial="Forbidden");write(child)
        assert admission_state()==before_start
        started=invoke("derive",input_json=key)
        assert started==invoke("derive",input_json=key) and started["phase"]=="ready"
        replay=admission_state()
        invoke("derive",input_json={**key,"purpose":"title" if purpose!="title" else "summary"},expected_denial="Conflict")
        assert admission_state()==replay
        target={**root,"run_id":child["run"]["run_id"]}
        # Probe a real alternate endpoint for each auxiliary purpose, before its first invocation.
        with closing(socket.socket()) as witness:
            witness.bind(("127.0.0.1",0));witness.listen();witness.settimeout(0.15)
            denied=copy.deepcopy(child);del denied["model_socket"]
            denied["model_endpoint"]=f"http://127.0.0.1:{witness.getsockname()[1]}/"
            write(denied);invoke("step",expected_denial="require a private model socket");write(child)
            try: peer,_=witness.accept()
            except TimeoutError:pass
            else:peer.close();raise AssertionError("Auxiliary call reached an unselected endpoint")
        assert not rows("SELECT invocation FROM runtime_invocations WHERE run_id=?",(target["run_id"],))
        result=invoke("step")
        assert result["phase"]=="completed" and result["final_text"] and result["invocations"]==1 and result["steps"]==1
        child_facts=trace(target);assert len(child_facts)==1 and child_facts[0]["purpose"]==purpose
        facts+=child_facts
        assert invoke("step")["final_text"]==result["final_text"]
        request,=rows("SELECT request FROM runtime_invocations WHERE run_id=?",(target["run_id"],))[0]
        wire=json.loads(request)
        assert wire["tools"]==[] and json.loads(wire["messages"][-1]["content"])=={"answer":final["final_text"]}
    assert len({f["usage"]["fact_id"] for f in facts})==5 and rows("SELECT count(*) FROM operations")==[(before,)]
    assert rows("SELECT count(*) FROM memory_entries")==[(0,)]
    reserved=rows("SELECT sum(reserved_invocations),sum(reserved_steps) FROM runtime_forks WHERE parent_run=?",(run,))[0]
    assert reserved==(3,3)
    (workspace/"proof.txt").write_text("replaced after deriving\n")
    invoke("show",expected_denial="VersionChanged")
    write(original)
    return dict(traces=facts,distinct_usage_facts=5,auxiliary_budget_reserved=3,auxiliary_tool_effects=0,
                alternate_endpoint_connections=0,automatic_memory_writes=0,changed_source_denied=True,denied_creates_without_writer_epoch=9,changed_purpose_retries_without_writer_epoch=3)
