#!/usr/bin/env python3.12
"""Pinned macOS CLI and 0.5B CPU model. No account, paid inference or project inputs."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "server/scripts"))
from local_test_model_memory import weight_slot


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    runtime = ROOT / "server/.local/model-runtime"
    lock = json.loads((ROOT / "server/config/local-model.lock.json").read_bytes())
    model = lock["model"]
    weight = runtime / (model["sha256"] + ".gguf")
    build = json.loads((runtime / "build.json").read_bytes())
    engine = runtime / "build/bin/llama-server"
    codex = os.getenv("ORANGE_CODEX_BIN")
    if not codex or not Path(codex).is_absolute() or digest(Path(codex)) != os.getenv("ORANGE_CODEX_BUILD_SHA256"):
        raise SystemExit("Use ./dev engine check codex to test a pinned local build")
    if (build["gpu_enabled"] or build["backend_commit"] != lock["backend"]["commit"]
            or model["repository"] != "Qwen/Qwen2.5-0.5B-Instruct-GGUF"
            or digest(engine) != build["executable_sha256"] or digest(weight) != model["sha256"]):
        raise SystemExit("Pinned local model or backend mismatch")
    cargo = ["cargo", "build", "--offline", "--locked", "-p", "orange-agent-adapter",
             "--example", "local_turn", "--message-format=json"]
    rows = subprocess.check_output(cargo, cwd=ROOT, timeout=600).splitlines()
    binary, = [m["executable"] for line in rows if (m := json.loads(line)).get("executable")
               and m["target"]["name"] == "local_turn"]
    with weight_slot(weight, model), tempfile.TemporaryDirectory(dir="/private/tmp") as tmp:
        base = Path(tmp)
        key = base / "token"
        key.write_text(secrets.token_hex(32))
        key.chmod(0o600)
        sock = base / "a.sock"
        args = [engine, "--model", weight, "--host", sock, "--api-key-file", key,
                "--alias", "orange-local", "--threads", "2", "--ctx-size", "4096",
                "--parallel", "1", "--n-gpu-layers", "0", "--no-warmup", "--no-webui", "--offline"]
        env = dict(HOME=tmp, TMPDIR=tmp, PATH="/usr/bin:/bin")
        with subprocess.Popen(args, cwd=tmp, env=env, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL) as proc:
            try:
                until = time.monotonic()+60
                while not sock.exists():
                    if proc.poll() is not None or time.monotonic() >= until:
                        raise SystemExit("Pinned model did not start")
                    time.sleep(.1)
                subprocess.run([binary, tmp], cwd=tmp, env=dict(env, ORANGE_CODEX_BIN=codex),
                               check=True, timeout=160)
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()


if __name__ == "__main__":
    main()
