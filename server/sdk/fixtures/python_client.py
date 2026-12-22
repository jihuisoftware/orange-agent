import json
import sys
import http.client
from orange_agent_sdk import AccountClient, ApiFailure, InvalidResponse

def run(request):
    try:
        client=AccountClient(request["origin"],request["token"],require_version=request.get("strict",False))
        if request["op"]=="wallet":value=client.wallet()
        elif request["op"]=="budgets":value=client.budgets(**{k:request[k] for k in ("after","limit") if k in request})
        elif request["op"]=="earnings":value=client.earnings(**{k:request[k] for k in ("after","limit") if k in request})
        else:value=client.budget_closure(request["root"])
        return {"value":value}
    except ApiFailure as exc:return {"error":"api","status":exc.status,"code":exc.code}
    except InvalidResponse:return {"error":"response"}
    except ValueError:return {"error":"input"}
    except (OSError,http.client.HTTPException):return {"error":"transport"}

raw=sys.stdin.buffer.read(8193)
assert len(raw)<=8192
print(json.dumps(run(json.loads(raw))))
