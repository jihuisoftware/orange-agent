#!/usr/bin/env python3.12
"""Drive the actual checkpoint panel with the consumer's fixed producer and 0.5B test asset."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

ROOT=Path(__file__).resolve().parents[1]
def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--server-repo",type=Path,required=True)
    cli.add_argument("--model-runtime-root",type=Path,required=True)
    cli.add_argument("--schedule-ui",action="store_true",help="Include restored foreground scheduled summaries")
    cli.add_argument("--summary-only",action="store_true")
    args=cli.parse_args()
    if args.summary_only and args.schedule_ui:cli.error("Choose a combined or standalone acceptance")
    server=args.server_repo.resolve(strict=True)
    desktop=subprocess.check_output(["git","rev-parse","HEAD"],cwd=ROOT,text=True).strip()
    lock=json.loads(subprocess.check_output(["git","show",desktop+":./config/runtime.lock.json"],cwd=ROOT))
    raw=subprocess.check_output(["git","show",lock["origin_commit"]+":server/config/local-model.lock.json"],cwd=server)
    model=json.loads(raw)["model"]
    assert model["sha256"]=="74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db" and model["bytes"]==491400032
    weight=args.model_runtime_root.resolve(strict=True)/(model["sha256"]+".gguf")
    with weight.open("rb") as file:assert weight.stat().st_size==model["bytes"] and hashlib.file_digest(file,"sha256").hexdigest()==model["sha256"]
    sys.path.insert(0,str(server/"scripts"))
    from local_test_model_memory import weight_slot
    with weight_slot(weight,model):
        subprocess.run([sys.executable,"scripts/check-managed-model.py","--model",weight,"--source-commit",desktop,*(["--summary-only"] if args.summary_only else ["--checkpoint-ui"]),*(["--schedule-ui"] if args.schedule_ui else [])],cwd=ROOT,check=True)
if __name__=="__main__":main()
