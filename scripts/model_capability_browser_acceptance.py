"""Inspect fixed public descriptors through a real login session in an explicitly supplied user Web build."""
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import queue
import subprocess
import sys
import threading
import time
from acceptance_origins import reserve_origins
from web_compute_checkout import built_compute_web

ROOT=Path(__file__).resolve().parents[1]

def sha(path):
    with path.open("rb") as stream:return hashlib.file_digest(stream,"sha256").hexdigest()

@contextmanager
def prepare(args):
    if not args.web_repo:
        yield None
        return
    web=args.web_repo.resolve(strict=True)
    if not args.capabilities_only:raise ValueError("Choose --capabilities-only for this Web profile")
    if subprocess.check_output(["git","status","--porcelain"],cwd=web):raise ValueError("The Web browser driver must be committed")
    source=subprocess.check_output(["git","rev-parse","HEAD"],cwd=web,text=True).strip()
    assert args.node and subprocess.check_output([args.node,"--version"],text=True).strip()=="v22.23.2"
    snapshot=json.loads((web/"docs/contracts/snapshot.json").read_bytes())["files"]
    for name in ("model-capabilities.pins.json","model-capabilities.schema.json","model-manifests.openapi.json","model-version.v1.json"):
        row=snapshot[name];path=web/"docs/contracts"/name
        assert row["sha256"]==sha(path) and subprocess.check_output(["git","show",row["source_commit"]+":"+row["source"]],cwd=ROOT)==path.read_bytes()
        assert subprocess.run(["git","merge-base","--is-ancestor",row["source_commit"],"HEAD"],cwd=ROOT).returncode==0
    cache=(args.npm_cache or web/".local/npm-cache").resolve(strict=True)
    with built_compute_web(web,args.node,cache) as (checkout,built):
        reserve_origins(43122)
        subprocess.run([sys.executable,checkout/"scripts/local-tls.py"],cwd=checkout,check=True)
        if args.static_site:
            site=args.static_site.resolve(strict=True)
            if not args.static_index_sha256 or sha(site/"index.html")!=args.static_index_sha256:raise ValueError("Installed site digest differs")
        else:
            if args.static_index_sha256:raise ValueError("An explicit site is required for its digest")
            site=checkout/"apps/web/dist"
        index=sha(site/"index.html")
        def verify(origin,token,receipts,revoke):
            driver=checkout/"apps/web/scripts/real-model-capabilities.mjs"
            with subprocess.Popen([args.node,driver],cwd=checkout/"apps/web",stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT,text=True,env=dict(os.environ,CI="true",PATH=str(Path(args.node).parent)+os.pathsep+os.environ["PATH"])) as child:
                try:
                    fixture=dict(api=origin,site=str(site),index=index,cookie="__Host-orange-user="+token,receipts=receipts,
                                 template=receipts["qwen-local-test-v1"]["descriptor"]["chat_template"]["template_sha256"])
                    child.stdin.write(json.dumps(fixture)+"\n");child.stdin.flush()
                    messages=queue.Queue()
                    def drain():
                        for line in child.stdout:messages.put(line)
                        messages.put(None)
                    threading.Thread(target=drain,daemon=True).start()
                    deadline=time.monotonic()+150;retracted=False;result=None
                    while time.monotonic()<deadline:
                        line=messages.get(timeout=max(.1,deadline-time.monotonic()))
                        if line is None:break
                        print(line.rstrip(),flush=True)
                        try:msg=json.loads(line)
                        except ValueError:continue
                        if msg.get("phase")=="profiles-reviewed":
                            assert not retracted and msg["versions"]==4
                            revoke();retracted=True
                            child.stdin.write("revoked\n");child.stdin.flush()
                        if "authenticated_versions" in msg:
                            result=msg
                            child.stdin.close()
                    status=child.wait(timeout=10)
                    if status or not retracted or not result:
                        raise ValueError(f"Incomplete browser proof: exit={status}, revoked={retracted}, terminal_receipt={result is not None}")
                    assert result["session_withdrawal_denied"] and result["old_receipt_hidden"] and result["reload_denied"]
                    assert result["source_index"]==index and {m["version"] for m in result["authenticated_versions"]}==set(receipts)
                    return dict(web_source=source,site_index_sha256=index,installed_site=args.static_site is not None,verified_records=4,
                                revoked_during_view=True,reload_denied=True,independent_web_source_sha256=built["source_inputs_sha256"])
                finally:
                    child.stdin.close()
                    if child.poll() is None:child.kill();child.wait()
        yield verify
