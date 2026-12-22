"""Drive the typed local Host with actual model-proposed operation IDs; no model-supplied privileged commands."""
import copy
import json
import hashlib
import os
import subprocess
import sqlite3
import uuid
from contextlib import closing
from pathlib import Path

class HostCase:
    def __init__(self,invoke,config,path,write,*,reference=None,reference_sha=None,peer=None,queue_input=False,tool_view=False,pause=False):
        self.verify_pause=pause;self.pause_proof=None
        self.tool_view=tool_view
        self.queue_input=queue_input
        self.update_text="The preceding tool result contains the answer. Reply now with its exact text. Do not call any more tools."
        self.peer=peer
        self.reference=reference;self.reference_sha=reference_sha;self.rig_projected=False
        self.invoke=invoke;self.config=config;self.path=path;self.write=write
        self.primary={"thread_id":"thread:"+str(uuid.uuid4()),"run_id":config["run"]["run_id"]}
        self.other={"thread_id":"thread:"+str(uuid.uuid4()),"run_id":"protocol-"+uuid.uuid4().hex}
        self.binding=None
    def send(self,kind,*,error=None,**values):
        answer=self.invoke("host-request",input_json={"schema_version":1,"command":{"type":kind,**values}},expected_host_code=error)
        if error:return None
        assert answer["schema_version"]==1 and answer["result"]["type"]!="error"
        return answer["result"]
    def counters(self):
        with closing(sqlite3.connect(Path(self.config["journal"]).resolve().as_uri()+"?mode=ro",uri=True)) as db:
            return db.execute("SELECT epoch,(SELECT count(*) FROM approvals),(SELECT count(*) FROM operations WHERE state='succeeded'),(SELECT count(*) FROM events) FROM runtime_host").fetchone()
    def begin(self):
        for r in [self.primary,self.other]:
            assert self.send("create_thread",thread_id=r["thread_id"])=={"type":"thread_created","thread_id":r["thread_id"]}
        receipt=self.send("start_run",target=self.primary,instruction=self.config["prompt"])
        assert receipt==self.send("start_run",target=self.primary,instruction=self.config["prompt"]) and receipt["phase"]=="ready"
        return self.invoke("show")
    def authorize(self,item):
        if self.queue_input:
            pending=self.send("run_control",target=self.primary)["snapshot"]
            assert pending["phase"]=="tools_pending" and pending["committed_model_responses"]==1 and pending["queued_inputs"]==0
            queue=dict(target=self.primary,input_id="reviewed-update",text=self.update_text)
            received=self.send("queue_input",**queue)["receipt"]
            assert received["state"]=="queued" and received==self.send("queue_input",**queue)["receipt"]
            before_denial=self.counters()
            self.send("queue_input",**{**queue,"text":"a different request"},error="conflict")
            assert self.counters()==before_denial
        if self.tool_view:
            proposed=self.send("review_tool",target=self.primary,operation_id=item["operation_id"])
            original=self.send("invocation_tool_view",target=self.primary,invocation_id=proposed["binding"]["invocation_id"])["view"]
            assert original["selection_revision"]=="0" and {t["name"] for t in original["tools"]}=={"read_file","list_directory","search_text","search_files"}
            request=dict(target=self.primary,change_id="final-text-only",expected_revision="0",tools=[])
            a=self.send("select_tool_view",**request)["view"]
            assert a["revision"]=="1" and a["tools"]==[] and a==self.send("select_tool_view",**request)["view"]
            frozen=self.send("review_tool",target=self.primary,operation_id=item["operation_id"])
            assert frozen==proposed
            denied=self.counters()
            self.send("select_tool_view",**{**request,"change_id":"stale","tools":["read_file"]},error="conflict")
            assert self.counters()==denied
        before=self.counters()
        review=self.send("review_tool",target=self.primary,operation_id=item["operation_id"])
        binding=review["binding"];self.binding=binding
        assert review["arguments"]==item["request"]["arguments"] and binding["argument_sha256"]==item["argument_digest"]
        assert binding["tool_version"]==item["tool_version"] and binding["tool_name"]=="read_file"
        if self.reference:
            with Path(self.reference).open("rb") as f:assert hashlib.file_digest(f,"sha256").hexdigest()==self.reference_sha
            with closing(sqlite3.connect(Path(self.config["journal"]).resolve().as_uri()+"?mode=ro",uri=True)) as db:
                call,=db.execute("SELECT call_id FROM operations WHERE operation_id=? AND run_id=? AND invocation=?",
                                 (item["operation_id"],self.primary["run_id"],binding["invocation_id"])).fetchone()
            original={"id":call,"tool":binding["tool_name"],"arguments":review["arguments"]}
            projected=json.loads(subprocess.check_output([self.reference],input=json.dumps(original),text=True,timeout=5,
                                                         cwd=self.path.parent,env={"PATH":os.defpath}))
            assert projected=={**original,"paired_result_id":call} and self.counters()==before
            self.rig_projected=True
        if self.peer:
            with closing(sqlite3.connect(Path(self.config["journal"]).resolve().as_uri()+"?mode=ro",uri=True)) as db:
                call,=db.execute("SELECT call_id FROM operations WHERE operation_id=? AND run_id=? AND invocation=? AND state='intended'",
                                 (binding["operation_id"],self.primary["run_id"],binding["invocation_id"])).fetchone()
            args=review["arguments"]
            no_ranges={"start_byte","max_bytes","start_line","end_line","expected_sha256"}
            assert args.get("path")=="proof.txt" and set(args)-{"path"}<=no_ranges
            assert all(args[name] is None for name in set(args)-{"path"})
            # The external single-file tool represents only absent optional limits. Approval
            # still uses the original complete E03 binding and its digest below.
            self.peer.agree(call,{"path":args["path"]})
            assert self.counters()==before
        assert len(binding["tool_execution_sha256"])==64 and binding["target"]==self.primary
        expiration=str(self.config["run"]["deadline_unix"])
        for key in ["target","step_id","argument_sha256"]:
            wrong=copy.deepcopy(binding)
            if key=="target":wrong[key]["thread_id"]=self.other["thread_id"]
            elif key=="step_id":wrong[key]="step-"+"f"*64
            else:wrong[key]="d"*64
            self.send("approve_tool",binding=wrong,expires_unix=expiration,error="forbidden")
        self.send("cancel_run",target={**self.primary,"thread_id":self.other["thread_id"]},error="forbidden")
        assert self.counters()==before
        ans=self.send("approve_tool",binding=binding,expires_unix=expiration)
        assert ans==self.send("approve_tool",binding=binding,expires_unix=expiration) and ans["binding"]==binding
        assert self.counters()[1:3]==(before[1]+1,before[2])
        if self.verify_pause:
            key=dict(target=self.primary,pause_id="after-approval")
            receipt=self.send("pause_run",**key)["receipt"]
            assert receipt["state"]=="paused" and self.send("pause_run",**key)["receipt"]==receipt
            reads=self.counters()
            assert self.send("active_pause",target=self.primary)["receipt"]==receipt and self.send("status",target=self.primary)["phase"]=="paused"
            assert self.counters()==reads
            prior_control=self.send("run_control",target=self.primary)["snapshot"]
            view=self.invoke("step")
            current_control=self.send("run_control",target=self.primary)["snapshot"]
            assert view["phase"]=="paused" and self.counters()[1:]==reads[1:]
            assert prior_control["model_invocations"]==current_control["model_invocations"] and prior_control["steps"]==current_control["steps"]
            assert self.send("resume_run",**key)["receipt"]["state"]=="resumed"
            later=dict(target=self.primary,pause_id="new-pause")
            assert self.send("pause_run",**later)["receipt"]["state"]=="paused"
            assert self.send("resume_run",**key)["receipt"]["state"]=="resumed"
            assert self.send("active_pause",target=self.primary)["receipt"]["pause_id"]==later["pause_id"]
            assert self.send("resume_run",**later)["receipt"]["state"]=="resumed"
            assert self.send("active_pause",target=self.primary)["receipt"] is None
            self.pause_proof=dict(approved_tool_waited=True,new_effects_while_paused=0,new_model_calls_while_paused=current_control["model_invocations"]-prior_control["model_invocations"],replayed_resume_kept_later_pause=True)
    def deliver_committed_result(self):
        if not self.binding or self.peer.result_sent:return
        with closing(sqlite3.connect(Path(self.config["journal"]).resolve().as_uri()+"?mode=ro",uri=True)) as db:
            row=db.execute("SELECT model_result FROM operations WHERE operation_id=? AND run_id=? AND invocation=? AND state='succeeded' AND context_applied=1",
                (self.binding["operation_id"],self.primary["run_id"],self.binding["invocation_id"])).fetchone()
        if row:self.peer.deliver(row[0])
    def finish(self):
        before=self.counters();assert self.send("status",target=self.primary)["phase"]=="completed"
        page=self.send("reconnect",target=self.primary,cursor=None,limit=1)["page"]
        rows=list(page["events"]);pages=1
        while page["next_page"] is not None:
            assert pages<=128
            page=self.send("reconnect",target=self.primary,cursor=page["next_page"],limit=2)["page"]
            rows.extend(page["events"]);pages+=1
        assert self.send("reconnect",target=self.primary,cursor=page["resume"],limit=5)["page"]["events"]==[]
        seq=[int(e["seq"]) for e in rows];assert seq==sorted(set(seq)) and pages>1
        models=[e for e in rows if e["event_name"]=="model.committed"]
        assert len(models)==2 and all(e["invocation_id"] and e["step_id"] and not e["operation_id"] for e in models)
        succeeded,=[e for e in rows if e["event_name"]=="operation.succeeded"]
        assert all(succeeded[k]==self.binding[k] for k in ["step_id","invocation_id","operation_id"])
        assert self.counters()==before
        # Cancel a different explicitly owned Run without issuing a model request.
        alternate=copy.deepcopy(self.config);alternate["run"]["run_id"]=self.other["run_id"]
        self.write(self.path,alternate)
        try:
            self.send("start_run",target=self.other,instruction="This request will be cancelled before dispatch")
            receipt=self.send("cancel_run",target=self.other);assert receipt==self.send("cancel_run",target=self.other) and receipt["phase"]=="cancelled"
        finally:self.write(self.path,self.config)
        with closing(sqlite3.connect(Path(self.config["journal"]).resolve().as_uri()+"?mode=ro",uri=True)) as db:
            assert db.execute("SELECT count(*) FROM runtime_invocations WHERE run_id=?",[self.other["run_id"]]).fetchone()==(0,)
        input_proof=None
        if self.queue_input:
            receipt=self.send("input_status",target=self.primary,input_id="reviewed-update")["receipt"]
            control=self.send("run_control",target=self.primary)["snapshot"]
            with closing(sqlite3.connect(Path(self.config["journal"]).resolve().as_uri()+"?mode=ro",uri=True)) as db:
                requests=db.execute("SELECT invocation,request FROM runtime_invocations WHERE run_id=? ORDER BY ordinal",[self.primary["run_id"]]).fetchall()
                retained,=db.execute("SELECT count(body) FROM agent_run_inputs WHERE run_id=?",[self.primary["run_id"]]).fetchone()
            counts=[sum(m["role"]=="user" and m["content"]==self.update_text for m in json.loads(payload)["messages"]) for _,payload in requests]
            assert counts==[0,1] and receipt["state"]=="applied" and receipt["invocation_id"]==requests[1][0] and retained==0
            assert control["phase"]=="completed" and control["stop_reason"]=="completed" and control["committed_model_responses"]==2 and control["queued_inputs"]==0
            input_proof=dict(per_step_occurrences=counts,original_tool_effects=1,retained_queue_bodies=retained,duplicate_dispatches=0,control=control)
        tool_proof=None
        if self.tool_view:
            captured=[self.send("invocation_tool_view",target=self.primary,invocation_id=event["invocation_id"])["view"] for event in models]
            assert [v["selection_revision"] for v in captured]==["0","1"] and len(captured[0]["tools"])==4 and captured[1]["tools"]==[]
            assert captured[0]["document_sha256"]!=captured[1]["document_sha256"]
            assert any(t["name"]==self.binding["tool_name"] and t["execution_sha256"]==self.binding["tool_execution_sha256"] for t in captured[0]["tools"])
            tool_proof=dict(snapshot_revisions=["0","1"],offered_counts=[4,0],unchanged_original_approval=True,
                            catalogue_documents=[v["document_sha256"] for v in captured],unoffered_effects=0)
        sidecar=self.peer.finish(self.invoke("show")["final_text"]) if self.peer else None
        return dict(version=1,pause=self.pause_proof,step_tool_views=tool_proof,queued_input=input_proof,codex_sidecar=sidecar,rig_provider_call_projected=self.rig_projected,actual_model_commits=len(models),approved_operations=1,typed_event_pages=pages,distinct_thread_cancellation=True,
                    cross_thread_approval_effects=0,readonly_epoch_preserved=True,cancelled_thread_model_calls=0)
