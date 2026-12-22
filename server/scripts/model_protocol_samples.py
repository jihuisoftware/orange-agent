"""Deterministic provider wire samples for the normal local adapter. No inference occurs here."""
import json


def encode(events):
    return b"".join(b"data: "+(e if isinstance(e,bytes) else json.dumps(e,ensure_ascii=False,separators=(",",":")).encode())+b"\r\n\r\n" for e in events)


def chat(case):
    def chunk(delta,finish=None):
        return {"id":"reply","choices":[{"index":0,"delta":delta,"finish_reason":finish}]}
    if case=="invalid_utf8":return b"data: \xff\n\n"
    if case=="disconnect":return encode([chunk({"content":"partial"})])
    if case=="missing_usage":
        return encode([chunk({"role":"assistant","content":"文件"}),chunk({},"stop"),b"[DONE]"])
    count=2 if case=="duplicate_call_id" else 1
    calls=[{"index":i,"id":"sample-call","type":"function","function":{"name":"read_file","arguments":'{"path":'}} for i in range(count)]
    more=[{"index":i,"function":{"arguments":'"文件.txt"}'}} for i in range(count)]
    return encode([chunk({"tool_calls":calls}),chunk({"tool_calls":more}),chunk({},"tool_calls"),b"[DONE]"])


def responses(case):
    if case=="invalid_utf8":return b"data: \xff\n\n"
    envelope={"id":"reply","object":"response","model":"local-fault-fixture"}
    events=[{"type":"response.created","response":{**envelope,"status":"in_progress"}}]
    outputs=[]
    count=2 if case=="duplicate_call_id" else 1
    for i in range(count):
        item={"type":"function_call","id":f"item-{i}","call_id":"sample-call","status":"in_progress","name":"read_file","arguments":""}
        events.append({"type":"response.output_item.added","output_index":i,"item":item})
        for data in ('{"path":','"文件.txt"}'):
            events.append({"type":"response.function_call_arguments.delta","output_index":i,"item_id":item["id"],"delta":data})
        end={**item,"arguments":'{"path":"文件.txt"}',"status":"completed"};outputs.append(end)
        events.append({"type":"response.output_item.done","output_index":i,"item":end})
    if case=="disconnect":return encode(events)
    terminal={**envelope,"status":"completed","output":outputs}
    if case!="missing_usage":terminal["usage"]={"input_tokens":15,"output_tokens":7,"total_tokens":22}
    events.append({"type":"response.completed","response":terminal})
    return encode(events+[b"[DONE]"])


def fixture(protocol,case,counting):
    if case=="count_429" or case=="generate_429" and not counting:
        return 429,"application/json",b'{"error":"test provider capacity"}'
    if counting:
        return 200,"application/json",json.dumps({"input_tokens":1000000 if case=="context_overflow" else 15}).encode()
    return 200,"text/event-stream",chat(case) if protocol=="chat_completions" else responses(case)
