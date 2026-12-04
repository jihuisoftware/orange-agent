"""Independent tasks for a live pinned small-model Host. All files and authority are test-owned."""
from contextlib import closing
import copy
import json
import os
from pathlib import Path
import secrets
import signal
import sqlite3
import subprocess
import time
import uuid

def exercise(config,write,path,invoke,binary,workspace):
    db=Path(config["journal"]).resolve()
    def rows(sql,params=()):
        with closing(sqlite3.connect(db.as_uri()+"?mode=ro",uri=True,timeout=2)) as c:return c.execute(sql,params).fetchall()
    def send(kind,**fields):
        reply=invoke("host-request",input_json={"schema_version":1,"command":{"type":kind,**fields}})
        assert reply["schema_version"]==1 and reply["result"]["type"]!="error"
        return reply["result"]
    def start(label,prompt,tools,limit):
        request=copy.deepcopy(config);run=label+"-"+uuid.uuid4().hex
        request["run"].update(run_id=run,deadline_unix=int(time.time())+900,max_invocations=limit,max_steps=12)
        write(path,request)
        target={"thread_id":"thread:"+uuid.uuid4().hex,"run_id":run}
        send("create_thread",thread_id=target["thread_id"])
        send("start_run",target=target,instruction=prompt)
        send("select_tool_view",target=target,change_id="initial",expected_revision="0",tools=tools)
        return target
    def review_read(target,item,allowed):
        review=send("review_tool",target=target,operation_id=item["operation_id"])
        a=review["arguments"];b=review["binding"]
        if b["tool_name"]!="read_file" or a["path"] not in allowed or any(v is not None for k,v in a.items() if k!="path"):
            raise RuntimeError("Unreviewed file read; no approval was issued")
        return a["path"],b
    def approve(binding):
        send("approve_tool",binding=binding,expires_unix=str(int(time.time())+120))
    def counts(t):
        r=t["run_id"]
        return dict(calls=rows("SELECT count(*) FROM runtime_invocations WHERE run_id=?",(r,))[0][0],
                    committed=rows("SELECT count(*) FROM runtime_invocations WHERE run_id=? AND state='committed'",(r,))[0][0],
                    operations=dict(rows("SELECT state,count(*) FROM operations WHERE run_id=? GROUP BY state",(r,))))
    try:
        simple=start("empty","Reply with the word orange. Answer directly.",[],1)
        done=invoke("step");assert done["phase"]=="completed" and "orange" in done["final_text"].lower()
        no_tools=counts(simple);assert no_tools=={"calls":1,"committed":1,"operations":{}}
        assert invoke("step")["final_text"]==done["final_text"] and counts(simple)==no_tools

        # Create two real, independently identifiable sources before asking the model for them.
        codes={key:"ORANGE"+secrets.token_hex(3).upper() for key in ["alpha.txt","beta.txt"]}
        for key,code in codes.items():
            with (workspace/key).open("x") as source:source.write(code+"\n")
        pair=start("two-files",'Use read_file on both selected files alpha.txt and beta.txt. Call read_file separately for each path. After both results, answer with both file codes.',["read_file"],4)
        seen=set();by_turn=[]
        while seen!=set(codes):
            view=invoke("step")
            if view["phase"]!="tools_pending":raise RuntimeError("Model did not request both selected sources")
            offered=set();bindings=[]
            for proposal in view["pending"]:
                key,binding=review_read(pair,proposal,set(codes)-seen-offered)
                offered.add(key);bindings.append(binding)
            if not offered:raise RuntimeError("No model-proposed operations to approve")
            for binding in bindings:approve(binding)
            for _ in offered:view=invoke("step")
            assert view["phase"]=="ready";seen|=offered;by_turn.append(len(offered))
            remaining=set(codes)-seen
            if remaining:
                only,=remaining
                send("queue_input",target=pair,input_id="next-file",text=f'Now call read_file on the remaining file {only}. Use the exact relative path.')
        send("select_tool_view",target=pair,change_id="answer",expected_revision="1",tools=[])
        send("queue_input",target=pair,input_id="answer",text="Return the two exact codes already supplied by the file tool. Do not call more tools.")
        view=invoke("step");assert view["phase"]=="completed" and all(code in view["final_text"] for code in codes.values())
        pair_facts=counts(pair);assert pair_facts["operations"]=={"succeeded":2} and pair_facts["calls"]==pair_facts["committed"]==len(by_turn)+1
        pair_facts.update(calls_proposed_per_turn=by_turn,both_distinct_sources_verified=True)
        assert counts(pair)=={k:pair_facts[k] for k in ["operations","calls","committed"]}

        missing=start("missing",'Call read_file on the exact path missing-proof.txt. The user wants the actual tool response.',["read_file"],2)
        for n in range(2):
            if n:send("queue_input",target=missing,input_id="second-attempt",text='I explicitly request a second read_file call on missing-proof.txt. Use exactly {"path":"missing-proof.txt"}.')
            view=invoke("step")
            assert view["phase"]=="tools_pending" and len(view["pending"])==1,"Missing-file retry must be proposed by the real model"
            approve(review_read(missing,view["pending"][0],{"missing-proof.txt"})[1])
            assert invoke("step")["phase"]=="ready"
        assert invoke("step")["phase"]=="limited"
        failure=counts(missing);assert failure=={"calls":2,"committed":2,"operations":{"failed":2}}
        assert send("run_control",target=missing)["snapshot"]["stop_reason"]=="execution_budget"

        stop=start("cancel","Write a long fictional account of sorting a box of postcards. Continue for at least one hundred sentences.",[],1)
        child=subprocess.Popen([binary,path,"step"],cwd=workspace,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,env={"PATH":os.defpath})
        try:
            until=time.monotonic()+25
            while not rows("SELECT 1 FROM runtime_invocations WHERE run_id=? AND state='dispatched'",(stop["run_id"],)):
                if child.poll() is not None or time.monotonic()>until:raise RuntimeError("Did not observe an outstanding local invocation")
                time.sleep(.005)
            child.send_signal(signal.SIGINT)
            out,err=child.communicate(timeout=25)
            if child.returncode or json.loads(out)["phase"]!="cancelled":raise RuntimeError("Dispatch-time cancel did not produce a terminal receipt: "+err[:120])
        finally:
            if child.poll() is None:child.kill();child.wait()
        stopped=counts(stop);assert stopped=={"calls":1,"committed":0,"operations":{}}
        assert send("status",target=stop)["phase"]=="cancelled" and counts(stop)==stopped
        return dict(no_tool=no_tools,two_files=pair_facts,repeated_error=failure,cancellation=stopped,
                    signal_after_durable_dispatch=True,real_model_tokens_before_cancellation_unmeasured=True)
    finally:write(path,config)
