#!/usr/bin/env python3.12
"""Check the pinned CLI with synthetic inputs. No account or project data."""
import hashlib
import json
import os
from pathlib import Path
import re
import runpy
import secrets
import select
import shlex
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


# The only forwarded endpoint is a fresh 0600 Unix socket in a 0700
# directory. The private test backend holds the same account-wide lock as
# the production node. Never reset, truncate or clear a recovery marker.
GPU_TRIAL = r"""
import fcntl, hashlib, json, os, secrets, select, stat, subprocess as sp, sys, tempfile, time
from pathlib import Path
os.umask(0o077)
uid=os.getuid()
assert uid!=0
pins,model=json.loads(sys.argv[1])
base=Path.home()/'.local/share/orange-personal'
runner=base/'run-llama12'
weight=Path('/var/snap/ollama/common/models/blobs')/('sha256-'+model)
def verify(path,expected):
    assert path.is_file() and not path.is_symlink()
    with path.open('rb') as f: assert hashlib.file_digest(f,'sha256').hexdigest()==expected
def idle():
    state=json.loads(sp.check_output([base/'node','--control',base/'state','status'],timeout=8))
    assert not state['paused'] and not state['quarantined'] and not state.get('active')
    return state['device'],state['peers']
def gpu(query):
    return sp.check_output(['/usr/bin/nvidia-smi',query,'--format=csv,noheader,nounits'],text=True,timeout=10).strip()
prior=idle()
for filename,pin in pins.items():verify(base/filename,pin)
verify(weight,model)
gpu_id=json.loads((base/'config.json').read_bytes())['nvidia']['uuid']
lock=Path('/run/user')/str(uid)/'orange-question.lock'
fd=os.open(lock,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
info=os.fstat(fd)
assert stat.S_ISREG(info.st_mode) and info.st_uid==uid and not info.st_mode & 0o077 and info.st_nlink==1
fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
assert os.fstat(fd).st_size==0 and lock.stat().st_ino==info.st_ino
assert not gpu('--query-compute-apps=pid')
free=dict(line.split(', ') for line in gpu('--query-gpu=uuid,memory.free').splitlines())
assert int(free[gpu_id])>=10500
with tempfile.TemporaryDirectory(dir='/tmp',prefix='oa-adapter-') as name:
    root=Path(name)
    sock=root/'a.sock'
    token=secrets.token_hex(32)
    key=root/'token'
    key.write_text(token)
    args=[runner,'--offline','--no-mmproj','--reasoning-budget','0','--chat-template-kwargs','{"enable_thinking":false}',
          '--model',weight,'--host',sock,'--api-key-file',key,'--alias','orange-local','--ctx-size','4096',
          '--threads','2','--parallel','1','--n-gpu-layers','99','--threads-http','2','--no-ui',
          '--no-ui-mcp-proxy','--jinja','--no-context-shift']
    env=dict(PATH='/usr/bin:/bin',HOME=name,TMPDIR=name,CUDA_VISIBLE_DEVICES=gpu_id,
             LLAMA_SERVER_ROUTER_PORT='0',LLAMA_SERVER_CHILD_ROLE='instance')
    with sp.Popen(args,cwd=name,env=env,stdin=sp.PIPE,pass_fds=(fd,),stdout=sp.DEVNULL,stderr=sp.DEVNULL) as proc:
        try:
            until=time.monotonic()+65
            while not sock.is_socket():
                if proc.poll() is not None or time.monotonic()>until: raise RuntimeError('9B unavailable')
                time.sleep(.1)
            assert str(proc.pid) in gpu('--query-compute-apps=pid').splitlines()
            print(json.dumps([str(sock),token]),flush=True)
            if not select.select([sys.stdin],[],[],190)[0] or sys.stdin.readline()!='done\n':
                raise RuntimeError('Adapter test interrupted')
        finally:
            # A managed llama.cpp instance treats abrupt EOF as a lost
            # parent. Send the router's normal exit command before EOF.
            try:
                if proc.poll() is None:
                    proc.stdin.write(b'cmd_router_to_child:exit\n')
                    proc.stdin.flush()
                proc.wait(timeout=25)
            except sp.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=10)
                raise
            finally:
                proc.stdin.close()
        assert proc.returncode==0, proc.returncode
    assert not gpu('--query-compute-apps=pid') and os.fstat(fd).st_size==0
os.close(fd)
assert idle()==prior and not root.exists()
print('GPU_ADAPTER 9B=true gpu=idle peers=unchanged scratch=removed',flush=True)
"""


def gpu_trial(host, binary, codex):
    if not __debug__ or not re.fullmatch(r'[a-z0-9_-]+@[A-Za-z0-9.-]+', host):
        raise ValueError("Use an existing private SSH session")
    control = Path(os.environ["ORANGE_ADAPTER_TEST_SOCKET"])
    if not control.is_socket() or control.stat().st_uid != os.getuid():
        raise ValueError("Invalid private control socket")
    ssh = ["ssh", "-T", "-F", "/dev/null", "-S", str(control), "-oBatchMode=yes",
           "-oForwardAgent=no", "-oProxyCommand=false", "-oStrictHostKeyChecking=yes"]
    subprocess.run([*ssh, "-O", "check", host], check=True, timeout=8)
    kit = runpy.run_path(str(ROOT/"server/distribution/personal/linux-node.py"))
    pins = {**kit["BACKEND"], "run-llama12":kit["PINS"]["run-llama12"]}
    model = "02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d"
    command = shlex.join(["python3","-IBu","-c",GPU_TRIAL,json.dumps([pins,model])])
    with tempfile.TemporaryDirectory(dir="/private/tmp") as tmp, subprocess.Popen(
            [*ssh, host, command], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as remote:
        try:
            if not select.select([remote.stdout],[],[],115)[0]:
                raise TimeoutError("Private model startup")
            line = remote.stdout.readline()
            if not line:
                raise RuntimeError("GPU preflight failed")
            path, token = json.loads(line)
            if not re.fullmatch(r"/tmp/oa-adapter-[a-z0-9_]+/a\.sock",path) or not re.fullmatch("[a-f0-9]{64}",token):
                raise ValueError("Unexpected private model endpoint")
            (Path(tmp)/"token").write_text(token)
            spec = ["-L",f"{tmp}/a.sock:{path}",host]
            subprocess.run([*ssh, "-O","forward",*spec], check=True, timeout=10)
            try:
                env=dict(HOME=tmp,TMPDIR=tmp,PATH="/usr/bin:/bin",ORANGE_CODEX_BIN=codex)
                subprocess.run([binary,tmp],cwd=tmp,env=env,check=True,timeout=160)
            finally:
                subprocess.run([*ssh, "-O","cancel",*spec],check=True,timeout=10)
            remote.stdin.write("done\n")
            remote.stdin.flush()
            if not select.select([remote.stdout],[],[],55)[0]:
                raise TimeoutError("No device cleanup receipt")
            receipt=remote.stdout.readline().strip()
            if receipt!="GPU_ADAPTER 9B=true gpu=idle peers=unchanged scratch=removed" or remote.wait(timeout=10):
                raise RuntimeError("Device cleanup not confirmed")
            print(receipt,flush=True)
        finally:
            remote.stdin.close()
            remote.wait(timeout=105)


def main():
    os.umask(0o077)
    codex = os.getenv("ORANGE_CODEX_BIN")
    if not codex or not Path(codex).is_absolute() or digest(Path(codex)) != os.getenv("ORANGE_CODEX_BUILD_SHA256"):
        raise SystemExit("Use ./dev engine check codex to test a pinned local build")
    cargo = ["cargo", "build", "--offline", "--locked", "-p", "orange-agent-adapter",
             "--example", "local_turn", "--message-format=json"]
    rows = subprocess.check_output(cargo, cwd=ROOT, timeout=600).splitlines()
    binary, = [m["executable"] for line in rows if (m := json.loads(line)).get("executable")
               and m["target"]["name"] == "local_turn"]
    if "ORANGE_ADAPTER_TEST_HOST" in os.environ or "ORANGE_ADAPTER_TEST_SOCKET" in os.environ:
        return gpu_trial(os.environ["ORANGE_ADAPTER_TEST_HOST"], binary, codex)
    runtime = ROOT / "server/.local/model-runtime"
    lock = json.loads((ROOT / "server/config/local-model.lock.json").read_bytes())
    model = lock["model"]
    weight = runtime / (model["sha256"] + ".gguf")
    build = json.loads((runtime / "build.json").read_bytes())
    engine = runtime / "build/bin/llama-server"
    if (build["gpu_enabled"] or build["backend_commit"] != lock["backend"]["commit"]
            or model["repository"] != "Qwen/Qwen2.5-0.5B-Instruct-GGUF"
            or digest(engine) != build["executable_sha256"] or digest(weight) != model["sha256"]):
        raise SystemExit("Pinned local model or backend mismatch")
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
