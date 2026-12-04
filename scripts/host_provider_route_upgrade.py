"""Compare the real v46 binary with the new writer and reader on the same closed journal."""
import json
import sqlite3
from contextlib import closing


def exercise(old,new,state,cfg,run,query,db,schema_after):
    def host(exe,command,code=None,config=None):
        out=run(exe,"host-request",input_data={"schema_version":1,"command":command},cfg_in=config)
        result=json.loads(out.stdout)["result"]
        if code:
            assert out.returncode and result=={"type":"error","code":code}, (command,result)
        else:
            out.check_returncode()
        return result

    def facts(file):
        return [query(file,q) for q in ("PRAGMA user_version","SELECT epoch FROM runtime_host","SELECT count(*) FROM events","SELECT count(*) FROM runtime_invocations")]

    target={"thread_id":"thread:v46","run_id":cfg["run"]["run_id"]}
    host(old,{"type":"create_thread","thread_id":target["thread_id"]})
    host(old,{"type":"start_quoted_run","target":target,"instruction":"Keep my file order.","paths":["b.txt","a.txt"]})
    before=facts(db)
    assert before[0]==[(46,)]
    host(new,{"type":"model_route","target":target},"unsupported_version")
    assert host(new,{"type":"quote_proof","target":target})["receipt"] is None and facts(db)==before
    broken=state/"broken-route.sqlite"
    broken.touch(mode=0o600)
    with closing(sqlite3.connect(db)) as source,closing(sqlite3.connect(broken)) as dest,dest:
        source.backup(dest)
        dest.execute("CREATE TRIGGER keep_run_model_route AFTER INSERT ON events BEGIN SELECT 1; END")
    hold={"type":"pause_run","target":target,"pause_id":"owner-hold"}
    saved=facts(broken)
    host(new,hold,"storage_unavailable",{**cfg,"journal":str(broken)})
    assert saved==facts(broken) and "model_route" not in {x[1] for x in query(broken,"PRAGMA table_info(runtime_runs)")}
    assert host(new,hold)["receipt"]["state"]=="paused"
    current=facts(db)
    assert current[0]==[(schema_after,)] and current[-1]==[(0,)]
    assert host(new,{"type":"model_route","target":target})["route"] is None
    host(new,{"type":"model_route","target":{**target,"thread_id":"thread:other"}},"forbidden")
    assert query(db,"SELECT quoted_paths,model_route FROM runtime_runs")==[('["b.txt","a.txt"]',None)]
    host(old,{"type":"status","target":target},"unsupported_version")
    assert facts(db)==current
    return dict(schema_before=46,schema_after=schema_after,legacy_paths_retained=True,phantom_routes=0,
                old_reader_refused=True,rollback=True,closed_read_epoch_preserved=True,model_calls=0)
