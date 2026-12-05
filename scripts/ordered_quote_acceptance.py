"""Exercise the explicit ordered-quotation contract with an owned workspace and actual model."""
import hashlib
import json
import sqlite3
import time
import uuid
from contextlib import closing


def verify(config, workspace, corpus, invoke, *, desktop=False):
    codes = corpus["file_codes"]
    paths = ["alpha.txt", "beta.txt"]
    for name in paths:
        with (workspace / name).open("x") as source:
            source.write(codes[name] + "\n")
    target = {"thread_id": "thread:" + uuid.uuid4().hex, "run_id": config["run"]["run_id"]}

    def send(kind, **fields):
        reply = invoke("host-request", input_json={"schema_version": 1, "command": {"type": kind, **fields}})
        return reply["result"]

    def rows(query):
        with closing(sqlite3.connect(config["journal"])) as db:
            db.execute("PRAGMA query_only=ON")
            return db.execute(query, (target["run_id"],)).fetchall()

    send("create_thread", thread_id=target["thread_id"])
    instruction = ('Call read_file twice. Use exactly {"path":"alpha.txt"} for the first call and '
                   'exactly {"path":"beta.txt"} for the other. Omit optional fields.')
    if desktop:
        instruction = ('Call read_file twice. Use exactly {"path":"alpha.txt"} and exactly '
                       '{"path":"beta.txt"}. Omit all optional fields.')
    start = send("start_quoted_run", target=target, instruction=instruction, paths=paths)
    assert start["phase"] == "ready" and send("quote_proof", target=target)["receipt"] is None
    remaining = set(paths)
    proposed = []
    for _ in paths:
        view = invoke("step")
        if view["phase"] != "tools_pending" or not view["pending"]:
            raise ValueError("Expected independently reviewable reads, observed phase " + view["phase"])
        invoke("step", expect_error=True)
        for item in view["pending"]:
            review = send("review_tool", target=target, operation_id=item["operation_id"])
            args, binding = review["arguments"], review["binding"]
            if binding["tool_name"] != "read_file" or args["path"] not in remaining:
                raise ValueError("Unselected or repeated read")
            if any(value is not None for key, value in args.items() if key != "path"):
                raise ValueError("The fixture only approves entire-file reads without optional arguments")
            remaining.remove(args["path"])
            send("approve_tool", binding=binding, expires_unix=str(int(time.time()) + 120))
            after = invoke("step")
        proposed.append(len(view["pending"]))
        assert after["phase"] == "ready"
        if not remaining:
            break
        name, = remaining
        send("queue_input", target=target, input_id="remaining", text="Read the remaining file using only " + json.dumps({"path": name}))
    assert not remaining
    for _ in range(2):
        final = invoke("step")
        if final["phase"] != "ready":
            break
    expected = "\n".join(codes[name] for name in paths)
    assert final["phase"] == "completed" and final["final_text"] == expected, "Model did not produce the ordered answer"
    receipt = send("quote_proof", target=target)["receipt"]
    response, = rows("SELECT p.body FROM responses p JOIN agent_quote_answers q USING(invocation) WHERE q.run_id=?")
    assert json.loads(response[0])["text"] == expected
    assert receipt["source_count"] == 2 and receipt["answer_sha256"] == hashlib.sha256(expected.encode()).hexdigest()
    states = rows("SELECT state,count(*) FROM operations WHERE run_id=? GROUP BY state")
    assert states == [("succeeded", 2)] and invoke("show")["final_text"] == expected
    raw = rows("SELECT body FROM responses WHERE run_id=? ORDER BY rowid")
    candidates = [json.loads(body) for body, in raw]
    committed = rows("SELECT count(*) FROM runtime_invocations WHERE run_id=? AND state='committed'")[0][0]
    retries = rows("SELECT count(*) FROM events WHERE run_id=? AND kind='model.quotation_retry_dispatched'")[0][0]
    assert retries in (0, 1) and committed == len(proposed) + 1 + retries == len(candidates)
    assert invoke("step")["final_text"] == expected and send("quote_proof", target=target)["receipt"] == receipt
    (workspace / paths[0]).write_text("changed after completion\n")
    invoke("show", expected_denial="VersionChanged")
    return {"instruction_profile":"desktop" if desktop else "corpus", "run_id":target["run_id"], "files":len(paths), "approved_reads":2,
            "calls_proposed_per_turn":proposed, "committed_model_calls":committed,
            "correction_calls":retries, "final_model_response_verified":True,
            "replaced_source_denied":True, "receipt":receipt}
