#!/usr/bin/env python3.12
"""Repeat explicit quotation on both real 0.5B adapters, with the same hidden two-file corpus."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import uuid

from loop_test_corpus import fixed, load

ROOT = Path(__file__).resolve().parents[1]
MODEL = "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--model-runtime", type=Path, required=True)
    parser.add_argument("--corpus", type=Path)
    parser.add_argument("--include-desktop", action="store_true", help="Also run the exact native-window instruction on each protocol")
    args = parser.parse_args()
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    if subprocess.check_output(["git", "status", "--porcelain"], cwd=ROOT):
        raise RuntimeError("Pinned committed source required")
    destination = ROOT / ".local/ordered-quotation-checks" / commit
    destination.mkdir(parents=True, exist_ok=True)
    corpus = args.corpus.resolve() if args.corpus else destination / "comparison-corpus.json"
    data = load(corpus) if args.corpus else fixed(corpus)
    digest = hashlib.sha256(corpus.read_bytes()).hexdigest()
    expected = "\n".join(data["file_codes"][p] for p in ("alpha.txt", "beta.txt"))
    expected_hash = hashlib.sha256(expected.encode()).hexdigest()
    evidence = destination / uuid.uuid4().hex
    evidence.mkdir(mode=0o700)
    results = []
    for protocol in ("chat_completions", "responses"):
        for attempt in range(1, 4 if args.include_desktop else 3):
            path = evidence / f"{protocol}-{attempt}.log"
            command = [sys.executable, "scripts/check-real-agent.py", "--model-protocol", protocol,
                       "--ordered-quote-corpus", corpus, "--model-runtime-root", args.model_runtime.resolve(strict=True)]
            if attempt == 3:
                command.append("--desktop-quote-instruction")
            with path.open("x") as out:
                run = subprocess.run(command, cwd=ROOT, stdout=out, stderr=subprocess.STDOUT,
                                     env={**os.environ,"CARGO_NET_OFFLINE":"true","PYTHONDONTWRITEBYTECODE":"1"}, timeout=1800)
            if run.returncode == 77:
                skip = json.loads(path.read_text().splitlines()[-1])
                assert skip["disposition"] == "skip_insufficient_model_memory" and skip["model_launched"] is False
                print(json.dumps(skip),flush=True)
                return 77
            print(path.read_text(), flush=True)
            run.check_returncode()
            result = json.loads(path.read_text().splitlines()[-1])
            case = result["ordered_quotes"]
            assert result["passed"] and result["model_stopped"] and result["model_sha256"] == MODEL
            assert result["model_protocol"] == protocol and result["corpus_sha256"] == digest
            assert case["instruction_profile"] == ("desktop" if attempt == 3 else "corpus")
            assert case["receipt"]["answer_sha256"] == expected_hash and case["receipt"]["source_count"] == 2
            assert case["approved_reads"] == result["approved_operations"] == 2
            assert case["final_model_response_verified"] and case["replaced_source_denied"]
            results.append(dict(protocol=protocol,attempt=attempt,test_run=result["test_run_id"],
                                log=str(path.relative_to(ROOT)),log_sha256=hashlib.sha256(path.read_bytes()).hexdigest(),**case))
    assert len({r["test_run"] for r in results}) == len({r["receipt"]["invocation_id"] for r in results}) == len(results) == (6 if args.include_desktop else 4)
    print(json.dumps(dict(server=commit,model_sha256=MODEL,corpus_sha256=digest,
                          explicit_quotation=True,independent_sessions=len(results),runs=results)),flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
