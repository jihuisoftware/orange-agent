#!/usr/bin/env python3
"""Orange Agent personal Ubuntu GPU question. Single prompt, no daemon install."""

import argparse
import contextlib
import fcntl
import hashlib
import http.client
import ipaddress
import json
import os
import re
import secrets
import shlex
import signal
import stat
import socket
import subprocess as sp
import sys
import tempfile
import time
import unicodedata
from pathlib import Path

PINS = {
    "qwen2.5:0.5b": "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db",
    "qwen3.5:9b": "02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d",
    "qwen3:14b": "a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e",
}
BASE = Path.home() / ".local/share/orange-personal"


def request(port, route, payload=None, secret=None):
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=90)
    try:
        headers = {"Content-Type": "application/json"}
        if secret:
            headers["Authorization"] = "Bearer " + secret
        c.request(
            "GET" if payload is None else "POST",
            route,
            None if payload is None else json.dumps(payload).encode(),
            headers,
        )
        response = c.getresponse()
        raw = response.read(524289)
        if len(raw) > 524288:
            raise ValueError("oversized response")
        if response.status != 200:
            if b"out of memory" in raw.lower() or b"not enough memory" in raw.lower():
                raise MemoryError("model memory limit")
            raise ValueError(f"{route} HTTP {response.status}")
        return json.loads(raw)
    finally:
        c.close()


def gpu():
    data = sp.check_output(
        ["nvidia-smi", "--query-gpu=memory.free", "--format=csv,noheader,nounits"],
        text=True,
        timeout=10,
    )
    return int(data.strip())


def active():
    return sp.check_output(
        ["nvidia-smi", "--query-compute-apps=pid", "--format=csv,noheader"],
        text=True,
        timeout=10,
    ).split()


def idle():
    return not active()


def pin(path, digest):
    if not path.is_file() or path.is_symlink():
        raise RuntimeError("缺少所选模型或指定后端，请核对安装位置。")
    with path.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != digest:
            raise RuntimeError("本机模型或推理后端与批准的摘要不符，已停止。")


@contextlib.contextmanager
def local_server(tmp, name):
    exe = BASE / "run-llama12"
    model = (
        BASE / "qwen2.5-0.5b-instruct-q4_k_m.gguf"
        if name == "qwen2.5:0.5b"
        else Path("/var/snap/ollama/common/models/blobs") / ("sha256-" + PINS[name])
    )
    pin(exe, "cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47")
    pin(
        Path("/usr/local/lib/ollama/llama-server"),
        "234b05b2138264f8fb263c3205e85f4c290e8afe5067e280a4f6f90cdac5696b",
    )
    pin(
        Path("/usr/local/lib/ollama/cuda_v12/libggml-cuda.so"),
        "245942cf8831559b210fe2c677c9f20c309e383c22dd419cd43dd37b528679a9",
    )
    pin(model, PINS[name])
    if not idle() or gpu() < RESERVE[name]:
        raise RuntimeError("GPU 正忙或可用显存不足，未加载模型。")
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    secret = secrets.token_hex(32)
    keys = tmp / "keys"
    keys.write_text(secret + "\n")
    deliberate = name == MODELS["14b"]
    with sp.Popen(
        [
            exe,
            "--host",
            "127.0.0.1",
            "--port",
            str(port),
            "--model",
            model,
            "--ctx-size",
            "4096",
            "--parallel",
            "1",
            "--gpu-layers",
            "99",
            "--threads",
            "4",
            "--api-key-file",
            keys,
            "--no-webui",
            "--offline",
            "--no-mmproj",
            "--reasoning-budget",
            "512" if deliberate else "0",
            "--reasoning-format",
            "deepseek",
            "--chat-template-kwargs",
            json.dumps({"enable_thinking": deliberate}),
        ],
        cwd=tmp,
        stdout=sp.DEVNULL,
        stderr=sp.DEVNULL,
        stdin=sp.DEVNULL,
    ) as child:
        try:
            for _ in range(150):
                if child.poll() is not None:
                    raise RuntimeError("未能加载 " + name)
                try:
                    if request(port, "/health", secret=secret).get("status") == "ok":
                        break
                except (ConnectionError, ValueError):
                    pass
                time.sleep(0.2)
            else:
                raise TimeoutError("server startup")

            def ask(messages):
                data = request(
                    port,
                    "/v1/chat/completions",
                    dict(
                        messages=messages,
                        stream=False,
                        temperature=0,
                        seed=42,
                        max_tokens=1024 if deliberate else 512,
                    ),
                    secret,
                )
                answer = data["choices"][0]
                text = answer["message"]["content"]
                if not isinstance(text, str) or re.search(r"</?think>", text, re.I):
                    raise RuntimeError("未取得可独立显示的最终结果。")
                return text, answer["finish_reason"] == "stop"

            if str(child.pid) not in active():
                raise RuntimeError("未确认模型在 GPU 上运行。")
            yield ask
        finally:
            child.terminate()
            try:
                child.wait(timeout=12)
            except sp.TimeoutExpired:
                child.kill()
                child.wait(timeout=10)
            for _ in range(25):
                if str(child.pid) not in active():
                    break
                time.sleep(0.2)
            else:
                raise RuntimeError("本次模型进程的显存释放尚未确认。")


MODELS = {"14b": "qwen3:14b", "9b": "qwen3.5:9b", "0.5b": "qwen2.5:0.5b"}
RESERVE = {"qwen3:14b": 13500, "qwen3.5:9b": 10500, "qwen2.5:0.5b": 4000}


def plain(text):
    return "".join(
        c for c in text if c == "\n" or not unicodedata.category(c).startswith("C")
    )


def check(text):
    if not text.strip() or len(text.encode("utf-8")) > 4096 or plain(text) != text:
        raise ValueError("问题必须是 1 至 4096 字节的文本。")
    return text


def interrupt(*_):
    raise KeyboardInterrupt


def answer(name, question):
    if sys.platform != "linux" or os.geteuid() == 0:
        raise RuntimeError("请使用 Ubuntu 普通账号。")
    for sig in (signal.SIGHUP, signal.SIGTERM):
        signal.signal(sig, interrupt)
    runtime = Path("/run/user") / str(os.getuid())
    if (
        runtime.is_symlink()
        or not runtime.is_dir()
        or runtime.stat().st_uid != os.getuid()
        or runtime.stat().st_mode & 0o077
    ):
        raise RuntimeError("缺少私有用户运行目录。")
    intent = os.open(runtime / "orange-owner-intent",
                     os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o600)
    try:
        info = os.fstat(intent)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid()
                or info.st_nlink != 1 or info.st_mode & 0o077):
            raise RuntimeError("机主优先标记不可核验。")
        os.utime(intent)
    finally:
        os.close(intent)
    fd = os.open(
        runtime / "orange-question.lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600
    )
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        meta = os.fstat(fd)
        if (not stat.S_ISREG(meta.st_mode) or meta.st_uid != os.getuid()
                or meta.st_nlink != 1 or meta.st_mode & 0o077):
            raise RuntimeError("GPU 租约文件不可核验。")
        if meta.st_size:
            raise RuntimeError("上一次推理的 GPU 回收尚未确认，请先恢复原节点。")
        if not idle() or gpu() < RESERVE[name]:
            raise RuntimeError("GPU 正忙或可用显存不足，未加载模型。")
        with tempfile.TemporaryDirectory(dir=runtime, prefix="oa-ask-") as directory:
            with local_server(Path(directory), name) as ask:
                text, done = ask([dict(role="user", content=question)])
        if not done or not isinstance(text, str) or not plain(text).strip():
            raise RuntimeError("回答为空或已截断，请缩短问题。")
        return plain(text).strip()
    finally:
        os.close(fd)


def ssh_target(value):
    if not re.fullmatch(r"[a-z_][a-z0-9_-]{0,31}@[0-9.]+", value) or value.startswith(
        "root@"
    ):
        raise ValueError("目标格式为普通用户名@局域网IPv4地址。")
    ip = ipaddress.IPv4Address(value.split("@")[1])
    if not any(
        ip in ipaddress.IPv4Network(net)
        for net in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
    ):
        raise ValueError("仅允许局域网目标。")
    return value


def main():
    os.umask(0o077)
    parser = argparse.ArgumentParser(
        description="Ubuntu 单次文字问答。使用已有的 GPU 后端和固定权重。"
    )
    parser.add_argument("--model", choices=MODELS, default="14b")
    where = parser.add_mutually_exclusive_group()
    where.add_argument(
        "--host", type=ssh_target, help="已核对 SSH 主机密钥的普通用户名@局域网IPv4地址"
    )
    where.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    name = MODELS[args.model]
    if args.worker:
        question = check(sys.stdin.buffer.read(4097).decode("utf-8"))
    else:
        print("目标", args.host or "本机 Ubuntu", "·", name, "· SHA-256", PINS[name])
        question = check(input("单次问题（不读取文件或历史对话） "))
        if input("只把上面这条问题交给所选模型？输入 y 确认 ").strip().lower() != "y":
            print("已取消。")
            return 1
    if args.host:
        # The remote program is fixed. Never interpolate a prompt in a command,
        # environment variable, Python source, file name or model option.
        program = Path(__file__).read_text(encoding="utf-8")
        command = shlex.join(
            ["/usr/bin/python3", "-I", "-c", program, "--worker", "--model", args.model]
        )
        result = sp.run(
            [
                "ssh",
                "-T",
                "-o",
                "StrictHostKeyChecking=yes",
                "-o",
                "ForwardAgent=no",
                "-o",
                "ClearAllForwardings=yes",
                "-o",
                "ConnectTimeout=8",
                "-o",
                "ServerAliveInterval=15",
                "-o",
                "ServerAliveCountMax=2",
                args.host,
                command,
            ],
            input=question.encode("utf-8"),
            stdout=sp.PIPE,
            timeout=200,
        )
        if result.returncode:
            raise RuntimeError("远端未确认成功，未自动重试。")
        response = json.loads(result.stdout)
        if (
            response.get("model") != PINS[name]
            or not isinstance(response.get("answer"), str)
            or not response["answer"].strip()
        ):
            raise ValueError("模型或回复不匹配。")
        print(plain(response["answer"]))
        return 0
    text = answer(name, question)
    print(json.dumps(dict(model=PINS[name], answer=text)) if args.worker else text)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (KeyboardInterrupt, EOFError):
        sys.exit("已取消，未自动重试。")
    except (
        ValueError,
        RuntimeError,
        MemoryError,
        OSError,
        sp.SubprocessError,
        KeyError,
        IndexError,
        TypeError,
    ) as err:
        print(
            "未取得完整回答。",
            str(err) if isinstance(err, RuntimeError) else type(err).__name__,
            file=sys.stderr,
        )
        sys.exit(2)
