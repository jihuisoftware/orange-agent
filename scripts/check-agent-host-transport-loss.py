#!/usr/bin/env python3.12
"""Kill the actual CLI after SQLite commits but before a Host reply can reach the client."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import tempfile
import time
from contextlib import closing

ROOT=Path(__file__).resolve().parents[1]

def query(db, sql, args=()):
    with closing(sqlite3.connect(db.as_uri()+"?mode=ro",uri=True,timeout=1)) as connection:
        return connection.execute(sql,args).fetchall()

def wire(command, version=1):
    return json.dumps({"schema_version":version,"command":command}).encode()

def lost_reply(binary,config,request,committed):
    # Fill the pipe before starting the process. The small reply needs one atomic write.
    read_fd,write_fd=os.pipe()
    try:
        os.set_blocking(write_fd,False)
        for size in (4096,1):
            try:
                while True: os.write(write_fd,b"x"*size)
            except BlockingIOError:
                pass
        os.set_blocking(write_fd,True)
        with subprocess.Popen([binary,config,"host-request"],stdin=subprocess.PIPE,stdout=write_fd,stderr=subprocess.PIPE) as child:
            try:
                child.stdin.write(wire(request))
                child.stdin.close()
                until=time.monotonic()+20
                while not committed():
                    if child.poll() is not None:raise RuntimeError("Host exited before the durable boundary")
                    if time.monotonic()>until:raise TimeoutError("No durable commit before the deadline")
                    time.sleep(.02)
                if child.poll() is not None:raise RuntimeError("Expected the committed reply to remain undelivered")
                child.kill()
                if child.wait(timeout=8)!=-9:raise RuntimeError("Host did not terminate by SIGKILL")
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=8)
    finally:
        os.close(write_fd)
        os.close(read_fd)

def main():
    if os.name!="posix":raise SystemExit("This process-loss test requires POSIX pipes and SIGKILL")
    rev=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):
        raise ValueError("A clean pinned checkout is required")
    home=ROOT/".local/host-transport-recovery"/rev
    home.mkdir(parents=True,exist_ok=True)
    cargo=shutil.which("cargo") or "/opt/homebrew/opt/rustup/bin/cargo"
    target=home/"target"
    env=dict(os.environ,CARGO_TARGET_DIR=str(target),CARGO_NET_OFFLINE="true",CARGO_INCREMENTAL="0",CARGO_PROFILE_DEV_DEBUG="0")
    subprocess.run([cargo,"build","--offline","--locked","-p","orange-agent-runtime","--example","local-agent"],cwd=ROOT,env=env,check=True)
    binary=target/"debug/examples/local-agent"
    with tempfile.TemporaryDirectory(prefix="lost-host-replies-",dir=home) as raw:
        root=Path(raw);state=root/"state";ws=root/"workspace"
        state.mkdir(mode=0o700);ws.mkdir(mode=0o700)
        db=state/"journal.sqlite";config=state/"config.json"
        cfg=dict(run=dict(owner="local-owner",run_id="fault-run",policy="read",environment="pending",model_version="unavailable",max_steps=5,max_invocations=2,max_output_tokens=32,deadline_unix=int(time.time())+900),
                 grant_id="first",workspace=str(ws),journal=str(db),private_roots=[str(state)],model_socket=str(state/"absent.sock"),model_key_file=str(state/"absent.key"),context_tokens=4096,prompt="fixture")
        def save_config():
            config.touch(mode=0o600,exist_ok=True);config.write_text(json.dumps(cfg))
        def cli(name,*args,data=None,expected_error=None):
            result=subprocess.run([binary,config,name,*args],input=data,capture_output=True,timeout=15)
            value=json.loads(result.stdout)
            if expected_error:
                assert result.returncode!=0 and value["result"]=={"type":"error","code":expected_error}
            else:result.check_returncode()
            return value
        def host(cmd,**opts):
            return cli("host-request",data=wire(cmd),**opts)["result"]
        def facts():
            return query(db,"SELECT (SELECT count(*) FROM runs),(SELECT count(*) FROM runtime_invocations),(SELECT count(*) FROM operations),(SELECT count(*) FROM events)")[0]
        save_config()
        cfg["run"]["environment"]=cli("grant-info")["environment"];save_config()
        scope=cli("workspace-consent","workspace")
        cfg["grant_id"]=scope["workspace_id"];cfg["run"]["environment"]=scope["environment"];save_config()
        thread={"type":"create_thread","thread_id":"thread:retry"}
        target={"thread_id":"thread:retry","run_id":"fault-run"}
        start={"type":"start_run","target":target,"instruction":"No model may advance until explicitly requested"}
        stop={"type":"cancel_run","target":target}
        lost_reply(binary,config,thread,lambda:query(db,"SELECT count(*) FROM agent_threads WHERE thread_id=?",("thread:retry",))==[(1,)])
        assert host(thread)["thread_id"]=="thread:retry"
        lost_reply(binary,config,start,lambda:query(db,"SELECT count(*) FROM agent_thread_runs WHERE run_id=?",("fault-run",))==[(1,)])
        before=facts()
        assert host(start)=={"type":"run_receipt","phase":"ready","target":target} and facts()==before
        host({**start,"instruction":"different bytes"},expected_error="conflict")
        assert facts()==before and before[:3]==(1,0,0)
        lost_reply(binary,config,stop,lambda:query(db,"SELECT phase FROM runtime_runs WHERE run_id=?",("fault-run",))==[("cancelled",)])
        after=facts()
        assert host(stop)=={"type":"cancellation_recorded","phase":"cancelled","target":target} and facts()==after
        assert query(db,"SELECT count(*) FROM events WHERE run_id=? AND kind='run.cancelled'",("fault-run",))==[(1,)]
        epoch=query(db,"SELECT epoch FROM runtime_host")
        message={"type":"reconnect","target":target,"limit":100}
        page=host(message)["page"]
        assert host(message)["page"]==page
        # Append an undecodable future event to this owned closed journal, as a future writer might.
        with closing(sqlite3.connect(db)) as writer,writer:
            writer.execute("INSERT INTO events(run_id,kind) VALUES(?,?)",("fault-run","future.unknown"))
        resume=host({**message,"cursor":page["resume"]})["page"]
        event,=resume["events"]
        assert event["event_name"]=="future.unknown" and event["class"]=="unrecognized"
        cur=facts()
        host({"type":"unrecognized_write","target":target},expected_error="invalid_request")
        cli("host-request",data=wire(stop,version=0),expected_error="unsupported_version")
        assert facts()==cur and cur[:3]==(1,0,0) and query(db,"SELECT epoch FROM runtime_host")==epoch
        print(json.dumps(dict(server=rev,binary_sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),committed_replies_lost=3,
                             signal="SIGKILL",original_binding_preserved=True,cancel_events=1,model_calls=0,tool_operations=0,
                             replayed_page_equal=True,future_event_kind=event["event_name"],unknown_writes=0,reads_preserved_epoch=True)),flush=True)

if __name__=="__main__":
    main()
