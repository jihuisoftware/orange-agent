"""Verify an explicit private provider, protocol and live credential scope using a real 0.5B host."""
from contextlib import closing
import json
import socket
import sqlite3


def exercise(config, write_config, invoke):
    def send(kind, **fields):
        return invoke("host-request", input_json={"schema_version":1,"command":{"type":kind,**fields}})["result"]

    target = {"thread_id":"thread:routing","run_id":config["run"]["run_id"]}
    route = invoke("local-route")
    assert route["policy"] == "local_only" and route["endpoint"]["kind"] == "local_model_host"
    send("create_thread", thread_id=target["thread_id"])
    start = send("start_routed_run", target=target,instruction="Reply with the single word orange.",route=route)
    assert start["phase"] == "ready"
    send("select_tool_view",target=target,change_id="no-tools",expected_revision="0",tools=[])
    pin = config["model_protocol"]
    config["model_protocol"] = "responses" if pin=="chat_completions" else "chat_completions"
    write_config(config)
    invoke("step",expected_denial="Forbidden")
    config["model_protocol"] = pin
    with closing(socket.socket()) as witness:
        witness.bind(("127.0.0.1",0))
        witness.listen()
        witness.settimeout(0.25)
        model_socket = config.pop("model_socket")
        config["model_endpoint"]=f"http://127.0.0.1:{witness.getsockname()[1]}/"
        write_config(config)
        invoke("step",expected_denial="require a private model socket")
        try:
            peer,_ = witness.accept()
        except TimeoutError:
            pass
        else:
            peer.close()
            raise AssertionError("Refused endpoint received a connection")
        config["model_socket"]=model_socket
        del config["model_endpoint"]
    write_config(config)
    with closing(sqlite3.connect(config["journal"])) as db:
        assert db.execute("SELECT count(*) FROM runtime_invocations").fetchone()==(0,)
        stored,=db.execute("SELECT model_route FROM runtime_runs WHERE run_id=?",(target["run_id"],)).fetchone()
        assert json.loads(stored)==route
    done=invoke("step")
    assert done["phase"]=="completed" and "orange" in done["final_text"].lower() and done["invocations"]==1
    assert invoke("show")==done
    return dict(route=route,protocol_substitution_denied=True,alternate_endpoint_connections=0,
                denied_model_calls=0,actual_model_calls=1,cold_resume_verified=True)
