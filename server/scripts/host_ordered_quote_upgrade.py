"""Verify v45 -> current with two real binaries and rollback of an interrupted migration."""
from contextlib import closing
import json
import sqlite3


def exercise(old, new, state, cfg, run, query, db, schema_after):
    def host(binary, command, code=None, config=None):
        p = run(binary, "host-request", input_data={"schema_version":1, "command":command}, cfg_in=config)
        result = json.loads(p.stdout)["result"]
        if code:
            assert p.returncode and result == {"type":"error", "code":code}, result
        else:
            p.check_returncode()
        return result

    def facts(path):
        return [query(path, sql) for sql in ("PRAGMA user_version","SELECT epoch FROM runtime_host","SELECT count(*) FROM events")]

    target = {"thread_id":"thread:v45", "run_id":cfg["run"]["run_id"]}
    host(old, {"type":"create_thread", "thread_id":target["thread_id"]})
    host(old, {"type":"start_run", "target":target, "instruction":"retain historical run"})
    pause = {"type":"pause_run", "target":target, "pause_id":"hold"}
    host(old, pause)
    before = facts(db)
    assert before[0] == [(45,)]
    host(new, {"type":"quote_proof", "target":target}, "unsupported_version")
    assert facts(db) == before
    cfg["run"]["run_id"] = "ordered"
    quoted = {"type":"start_quoted_run", "target":{**target, "run_id":"ordered"},
              "instruction":"quote my file", "paths":["one.txt","two.txt"]}
    broken = state / "broken-quotes.sqlite"
    broken.touch(mode=0o600)
    with closing(sqlite3.connect(db)) as source, closing(sqlite3.connect(broken)) as dest, dest:
        source.backup(dest)
        dest.execute("CREATE TABLE agent_quote_answers(prior INTEGER)")
        dest.execute("INSERT INTO agent_quote_answers VALUES(7)")
    saved = facts(broken)
    host(new, quoted, "storage_unavailable", {**cfg, "journal":str(broken)})
    assert facts(broken) == saved and query(broken,"SELECT prior FROM agent_quote_answers") == [(7,)]
    assert "quoted_paths" not in {row[1] for row in query(broken,"PRAGMA table_info(runtime_runs)")}
    assert host(new, quoted) == host(new, quoted)
    host(new, {**quoted,"paths":list(reversed(quoted["paths"]))}, "conflict")
    host(new, {"type":"quote_proof","target":target}, "unsupported_action")
    assert host(new, {"type":"active_pause","target":target})["receipt"]["state"] == "paused"
    assert host(new, {"type":"quote_proof","target":quoted["target"]})["receipt"] is None
    assert query(db, "SELECT count(*) FROM agent_quote_answers") == [(0,)]
    current = facts(db)
    assert current[0] == [(schema_after,)]
    host(old, {"type":"status","target":target}, "unsupported_version")
    assert facts(db) == current
    return dict(schema_before=45,schema_after=schema_after,old_pause_retained=True,old_reader_refused=True,
                phantom_quote_proofs=0,read_only_epoch_preserved=True,rollback=True,ordered_replay_conflict=True)
