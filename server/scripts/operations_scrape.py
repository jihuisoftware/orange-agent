"""Check every exported series against the local operations dictionary and forbidden trace values."""
import json
from pathlib import Path
import re
import socket

ROOT=Path(__file__).resolve().parents[1]


def address():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1",0))
        return "127.0.0.1:"+str(sock.getsockname()[1])


def values(request,origin,forbidden=()):
    status,headers,body=request(origin,"/metrics/operations")
    assert status==200 and headers["cache-control"]=="no-store" and "text/plain" in headers["content-type"]
    text=body.decode()
    assert all(str(v) not in text for v in forbidden) and "{" not in text
    dictionary=json.loads((ROOT/"contracts/registry/platform-operations-metrics.v1.json").read_bytes())
    assert dictionary["labels"]==[]
    names={row["metric"]:row for row in dictionary["gauges"]};found={}
    for line in text.splitlines():
        if line.startswith("#"):continue
        name,value=line.split()
        assert re.fullmatch("[0-9]+",value) and name in names and name not in found
        assert text.count("# TYPE "+name+" gauge\n")==1 and text.count("# HELP "+name+" "+names[name]["help"]+"\n")==1
        found[name]=int(value)
    assert all(r["metric"] in found for r in names.values() if not r["column"].startswith("oldest_"))
    return {names[k]["column"]:v for k,v in found.items()}


def verify_dashboard(request, origin, web, readings, forbidden=()):
    """Cross-check a new HTML snapshot and a real mobile Chrome against database-backed gauge readings."""
    import shutil
    import subprocess
    status, headers, body = request(origin, "/operations")
    assert status == 200 and headers["content-type"].startswith("text/html")
    assert headers["cache-control"] == "no-store" and headers["x-content-type-options"] == "nosniff"
    assert "frame-ancestors 'none'" in headers["content-security-policy"]
    assert all(str(value).encode() not in body for value in forbidden)
    assert request(origin, "/operations", headers={"Host": "foreign.invalid"})[0] == 421
    assert request(origin, "/operations", method="POST")[0] == 405
    dictionary = json.loads((ROOT / "contracts/registry/platform-operations-metrics.v1.json").read_bytes())
    metrics = [{"title": g["title"], "unit": g["unit"], "value": readings.get(g["column"])}
               for g in dictionary["gauges"]]
    node = shutil.which("node")
    assert node and subprocess.check_output([node, "--version"], text=True).strip() == "v22.23.2"
    subprocess.run([node, ROOT / "scripts/operations_dashboard_browser.mjs"],
                   input=json.dumps({"web": str(web), "origin": origin, "metrics": metrics}), text=True,
                   check=True, timeout=45)
