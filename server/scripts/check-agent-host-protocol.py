#!/usr/bin/env python3.12
"""Qualify the typed Host using real closed journals and independently built previous and current executables."""
import argparse
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tarfile
import tempfile
import time
from checkpoint_runtime_source import unpack_runtime
from shared_runtime_exports import verified_exports

ROOT=Path(__file__).resolve().parents[1]
PRIOR="beef3f02b841db4a74dd7f15191eac37f0b46862"

def sqlite_fact(path,query,params=()):
    with closing(sqlite3.connect(path.as_uri()+"?mode=ro",uri=True)) as db:return db.execute(query,params).fetchall()

def main():
    cli=argparse.ArgumentParser()
    cli.add_argument("--node",type=Path,default=shutil.which("node"))
    kind=cli.add_mutually_exclusive_group()
    for option in ("input-queue","input-history","tool-view","pause","ordered-quote","quote-path-upgrade","provider-route","attribution","rate-observations"):
        kind.add_argument("--"+option,action="store_true")
    a=cli.parse_args()
    prior_commit="9374b5e0b1df621d2f48f3a6bb0d51912048145b" if a.input_queue else PRIOR
    if a.input_history:prior_commit="0ce76b981ee76d0ea373baca9c8c3dea5d51a156"
    if a.tool_view:prior_commit="4b3292287d0b9bb3cee939db1634cdf14e26b2c5"
    if a.rate_observations:prior_commit="246aa3510f7c705d7a061314a2597c91303e3626"
    if a.attribution:prior_commit="8515d6d59562a7fbfc044e599c9d3e38257bbe25"
    if a.provider_route:prior_commit="6f372f0ca753f436c7e5da347bef10616d56bb1a"
    if a.ordered_quote:prior_commit="f3edf20ae65e1139b843f0a3fbd5f7c740a32c1e"
    if a.quote_path_upgrade:prior_commit="b48a0b6ce6f65b5f47298f176f87958fba4481a1"
    if a.pause:prior_commit="2034c145a10821ec69c77faa9fdf80111dfcfea4"
    if not a.node or subprocess.check_output([a.node,"--version"],text=True).strip()!="v22.23.2":raise RuntimeError("Use the locked Node 22.23.2")
    wire=json.loads(subprocess.check_output([a.node,"scripts/check-agent-host-wire.mjs"],cwd=ROOT));fixture=json.loads((ROOT/"contracts/fixtures/agent-host.v1.json").read_bytes())
    op=fixture["valid"][4]["command"]["binding"];data=[fixture["owner"],op["target"],op["invocation_id"],op["operation_id"]]
    def step(label,values):
        packed=json.dumps(values,sort_keys=True,separators=(",",":")).encode()
        return "step-"+hashlib.sha256(b"orange-request-v1\0"+label.encode()+b"\0"+packed).hexdigest()
    assert wire["operation_step"]==op["step_id"]==step("agent.host.operation-step.v1",data)
    assert wire["model_step"]==fixture["model_step"]==step("agent.host.model-step.v1",data[:-1])
    assert wire["cursor_after"]=="9007199254740993" and wire["cursor_through"]==str(2**63-1) and wire["wire_requests"]==7
    current_schema=json.loads((ROOT/"config/journal-schema.json").read_bytes())["user_version"]
    commit=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    if subprocess.check_output(["git","status","--porcelain"],cwd=ROOT):raise ValueError("Committed source required")
    cargo=shutil.which("cargo") or "/opt/homebrew/opt/rustup/bin/cargo"
    release=ROOT/".local/host-protocol-releases"/commit;release.mkdir(parents=True,exist_ok=True)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="host-wire-",dir=release) as raw:
        tmp=Path(raw).resolve();archive,digest=verified_exports(ROOT,commit,tmp,release)
        src=unpack_runtime(archive,digest,tmp/"current",ROOT)
        previous=tmp/"prior";previous.mkdir()
        with tempfile.TemporaryFile() as f:
            subprocess.run(["git","archive","--format=tar",prior_commit],cwd=ROOT,stdout=f,check=True);f.seek(0)
            with tarfile.open(fileobj=f) as tar:tar.extractall(previous,filter="data")
        binaries=[]
        for role,tree in [("current",src),("prior",previous)]:
            target=tmp/(role+"-target");env={**os.environ,"CARGO_TARGET_DIR":str(target),"CARGO_NET_OFFLINE":"true"}
            if role=="current":
                for pkg,select in [("orange-protocol","agent_host::tests"),("orange-agent-runtime","host_protocol_tests")]:
                    subprocess.run([cargo,"test","--offline","--locked","-p",pkg,"--lib",select],cwd=tree,env=env,check=True)
            subprocess.run([cargo,"build","--offline","--locked","-p","orange-agent-runtime","--example","local-agent"],cwd=tree,env=env,check=True)
            exe=target/"debug/examples"/("local-agent.exe" if os.name=="nt" else "local-agent");binaries.append(exe)
        new,old=binaries
        with new.open("rb") as n,old.open("rb") as o:
            hashes={"current":hashlib.file_digest(n,"sha256").hexdigest(),"prior":hashlib.file_digest(o,"sha256").hexdigest()}
        assert hashes["current"]!=hashes["prior"]
        state=tmp/"state";state.mkdir();workspace=tmp/"workspace";workspace.mkdir();db=state/"journal.sqlite";cfgfile=state/"config.json"
        cfg=dict(run=dict(owner="wire-owner",run_id="legacy",policy="read",environment="unset",model_version="offline",max_steps=3,max_invocations=2,max_output_tokens=64,deadline_unix=int(time.time())+1200),
                 grant_id="legacy",workspace=str(workspace),private_roots=[str(state)],journal=str(db),model_socket=str(state/"offline.sock"),model_key_file=str(state/"absent.key"),context_tokens=4096,prompt="private historical instruction")
        def run(exe,verb,*args,input_data=None,cfg_in=None):
            cfgfile.write_text(json.dumps(cfg if cfg_in is None else cfg_in))
            return subprocess.run([exe,cfgfile,verb,*args],input=None if input_data is None else json.dumps(input_data),env={"PATH":os.defpath},capture_output=True,text=True,timeout=20)
        def host(command,code=None,cfg_in=None,version=1):
            p=run(new,"host-request",input_data=dict(schema_version=version,command=command),cfg_in=cfg_in)
            payload=json.loads(p.stdout)
            assert payload["schema_version"]==1
            if code:assert p.returncode!=0 and payload=={"schema_version":1,"result":{"type":"error","code":code}},(command,payload)
            else:assert p.returncode==0,(command,p.stderr[:150],payload)
            return payload["result"]
        first=dict(thread_id="legacy:legacy",run_id="legacy")
        host({"type":"unknown"},code="unsupported_version",version=99);host({"type":"cancel_run","target":first,"approve_all":True},code="invalid_request")
        assert not db.exists() and not list(state.glob("*.host-lock"))
        cfg["run"]["environment"]=json.loads(run(old,"grant-info").stdout)["environment"]
        w=json.loads(run(old,"workspace-consent","explicit-ws").stdout);cfg["grant_id"]=w["workspace_id"];cfg["run"]["environment"]=w["environment"]
        if a.rate_observations:
            from host_rate_observation_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.attribution:
            from host_tool_view_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema,attribution=True)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.quote_path_upgrade:
            from host_quote_path_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.provider_route:
            from host_provider_route_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.ordered_quote:
            from host_ordered_quote_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.pause:
            from host_pause_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.tool_view:
            from host_tool_view_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.input_history:
            from host_input_upgrade import history
            actual=history(old,new,cfg,run,sqlite_fact,db)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        if a.input_queue:
            from host_input_upgrade import exercise
            actual=exercise(old,new,state,cfg,run,sqlite_fact,db,current_schema)
            print(json.dumps(dict(source=commit,prior=prior_commit,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,**actual)),flush=True)
            return
        prior=run(old,"start");prior.check_returncode();assert json.loads(prior.stdout)["phase"]=="ready"
        facts=lambda file:(sqlite_fact(file,"PRAGMA user_version"),sqlite_fact(file,"SELECT epoch FROM runtime_host"),sqlite_fact(file,"SELECT count(*) FROM events"))
        original=facts(db);assert original[0]==[(41,)]
        hidden_socket={**cfg,"model_socket":str(workspace/"accidentally-exposed.sock")}
        host(dict(type="locate_run",run_id="legacy"),code="forbidden",cfg_in=hidden_socket)
        saved=cfgfile;cfgfile=workspace/"misplaced-private-config.json"
        host(dict(type="locate_run",run_id="legacy"),code="forbidden")
        assert run(new,"grant-info").returncode!=0 and facts(db)==original
        cfgfile=saved
        if os.name=="posix":
            linked=state/"linked-config.json";linked.symlink_to(saved)
            refused=subprocess.run([new,linked,"host-request"],input=json.dumps({"schema_version":1,"command":{"type":"locate_run","run_id":"legacy"}}),capture_output=True,text=True)
            assert refused.returncode!=0 and json.loads(refused.stdout)["result"]["code"]=="forbidden" and facts(db)==original
        assert host(dict(type="locate_run",run_id="legacy"))==dict(type="run_receipt",target=first,phase="ready")
        assert facts(db)==original
        page=host(dict(type="reconnect",target=first,limit=3))
        assert page["page"]["target"]==first and "private historical instruction" not in json.dumps(page) and facts(db)==original
        assert host(dict(type="status",target=first))["phase"]=="ready" and facts(db)==original
        host(dict(type="cancel_run",target={**first,"thread_id":"thread:foreign"}),code="forbidden")
        assert facts(db)==original
        damaged=state/"interrupted.sqlite";damaged.touch(mode=0o600,exist_ok=False)
        with closing(sqlite3.connect(db)) as source,closing(sqlite3.connect(damaged)) as dest,dest:
            source.backup(dest);dest.execute("CREATE TABLE agent_thread_runs(prior_value INTEGER)");dest.execute("INSERT INTO agent_thread_runs VALUES(12)")
        copy_cfg={**cfg,"journal":str(damaged)};prior_state=facts(damaged)
        host(dict(type="create_thread",thread_id="thread:review"),code="storage_unavailable",cfg_in=copy_cfg)
        assert facts(damaged)==prior_state and sqlite_fact(damaged,"SELECT prior_value FROM agent_thread_runs")==[(12,)] and sqlite_fact(damaged,"SELECT count(*) FROM sqlite_schema WHERE name='agent_threads'")==[(0,)]
        host(dict(type="create_thread",thread_id="thread:review"))
        assert sqlite_fact(db,"PRAGMA user_version")==[(current_schema,)] and sqlite_fact(db,"SELECT thread_id FROM agent_thread_runs WHERE run_id='legacy'")==[("legacy:legacy",)]
        assert "UnsupportedVersion" in run(old,"show").stderr
        for id in ("new-a","new-b"):
            cfg["run"]["run_id"]=id
            start=dict(type="start_run",target=dict(thread_id="thread:review",run_id=id),instruction="no model dispatch")
            assert host(start)==host(start)
            before=facts(db)
            assert host(dict(type="locate_run",run_id=id))==dict(type="run_receipt",target=start["target"],phase="ready")
            host(dict(type="locate_run",run_id="never-created"),code="forbidden")
            assert facts(db)==before
        assert sqlite_fact(db,"SELECT count(*) FROM agent_thread_runs WHERE thread_id='thread:review'")==[(2,)]
        view=facts(db);host(dict(type="reconnect",target=first,cursor={"target":first,"after":"01"},limit=10),code="invalid_cursor");assert facts(db)==view
        assert sqlite_fact(db,"SELECT (SELECT count(*) FROM runtime_invocations),(SELECT count(*) FROM operations)")==[(0,0)]
        print(json.dumps(dict(source=commit,prior=PRIOR,archive=archive.name,archive_sha256=digest,identical_exports=2,cli_sha256=hashes,schema_before=41,schema_after=current_schema,
            closed_v41_read_preserved_epoch=True,rollback=True,legacy_thread_preserved=True,named_thread_runs=2,invalid_version_effects=0,model_calls=0,
            old_writer_refused=True,authorized_run_lookup=True,private_config_and_ipc_excluded=True,wire=wire)),flush=True)
if __name__=="__main__":main()
