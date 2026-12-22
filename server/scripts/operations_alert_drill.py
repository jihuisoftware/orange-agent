"""Observe alert state transitions through a private, temporary Prometheus evaluating the shipped rules."""
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import tempfile
import time
from urllib.parse import urlencode, urlsplit

from operations_scrape import address


def drill(program, monitoring, request, observer, set_available, clear_fixtures, forbidden):
    target = urlsplit(observer)
    assert target.scheme=="http" and target.hostname=="127.0.0.1" and target.port
    template=(monitoring/"prometheus.local.yml").read_text()
    assert template.count("127.0.0.1:9411")==1
    endpoint=address()
    with tempfile.TemporaryDirectory(prefix="orange-observer-alerts-") as raw:
        folder=Path(raw)
        (folder/"prometheus.yml").write_text(template.replace("127.0.0.1:9411",target.netloc))
        shutil.copyfile(monitoring/"operations.rules.yml",folder/"operations.rules.yml")
        with (folder/"prometheus.log").open("wb") as out:
            # No remote storage, discovery, notification endpoints or public listeners in this fixture.
            child=subprocess.Popen([program,"--config.file=prometheus.yml","--storage.tsdb.path=state",
                                    "--web.listen-address="+endpoint],cwd=folder,stdout=out,stderr=subprocess.STDOUT,
                                    env={"PATH":os.defpath,"HOME":raw,"TMPDIR":raw})
            try:
                def api(path):
                    if child.poll() is not None:raise RuntimeError("Local Prometheus exited")
                    try:status,_,body=request("http://"+endpoint,path)
                    except (ConnectionRefusedError,ConnectionResetError):return None
                    if status==503:return None
                    assert status==200,path
                    result=json.loads(body)
                    assert result["status"]=="success"
                    return result["data"]

                def wait(predicate,deadline,description):
                    until=time.monotonic()+deadline
                    while time.monotonic()<until:
                        if predicate():
                            print(json.dumps({"observed_phase":description}),flush=True)
                            return
                        time.sleep(2)
                    raise TimeoutError("Real alert evaluator did not reach "+description)

                def current_alerts():
                    result=api("/api/v1/alerts")
                    if result is None:return None
                    alerts=result["alerts"]
                    encoded=json.dumps(alerts)
                    assert all(str(v) not in encoded for v in forbidden)
                    for alert in alerts:
                        labels=alert["labels"]
                        assert set(labels)=={"alertname","instance","job","module","owner","severity"}
                        assert labels["job"]=="orange-admin-operations" and labels["instance"]==target.netloc
                        assert re.fullmatch(r"docs/operations/alert-response.md#[a-z-]+",alert["annotations"]["runbook"])
                    return {a["labels"]["alertname"]:a["state"] for a in alerts}
                def vector(expr):
                    data=api("/api/v1/query?"+urlencode({"query":expr}))
                    if data is None or len(data["result"])!=1:return None
                    return float(data["result"][0]["value"][1])
                names={"OrangeWorkerLeaseUncertain","OrangeReconciliationOpen","OrangeCheckoutBacklog"}
                def firing():
                    states=current_alerts() or {}
                    return all(states.get(name)=="firing" for name in names)
                wait(firing,370,"three_database_alerts_firing")
                try:
                    set_available(False)
                    wait(lambda:(current_alerts() or {}).get("OrangeControlObserverDown")=="firing",125,"observer_outage_firing")
                finally:
                    set_available(True)
                if clear_fixtures is None:
                    wait(lambda:vector('up{job="orange-admin-operations"}')==1 and
                         vector('orange_platform_unknown_attempts')==1 and
                         vector('orange_platform_due_checkout_events')==1 and
                         (vector('orange_platform_unresolved_reconciliation_cases') or 0)>=1 and
                         (states:=current_alerts()) is not None and names.issubset(states) and "OrangeControlObserverDown" not in states,
                         95,"healthy_scrape_with_unresolved_incidents_retained")
                else:
                    clear_fixtures()
                    wait(lambda:vector('up{job="orange-admin-operations"}')==1 and
                     vector('orange_platform_unknown_attempts + orange_platform_due_checkout_events + orange_platform_unresolved_reconciliation_cases')==0
                     and current_alerts()=={},95,"healthy_scrape_and_alerts_cleared")
            finally:
                if child.poll() is None:
                    child.send_signal(signal.SIGTERM)
                    try:child.wait(timeout=12)
                    except subprocess.TimeoutExpired:child.kill();child.wait();raise
    print(json.dumps({"live_rules":4,"database_outage":True,"local_alert_api":True,"case_lease_checkout_inputs":"seeded" if clear_fixtures is not None else "statement_scan_transport_loss_signed_webhook"},sort_keys=True),flush=True)
