#!/usr/bin/env python3
"""User-launched, per-model personal node. Never replace the installed service."""

import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import stat
import tempfile
import uuid

BASE = Path.home() / ".local/share/orange-personal"
STATE = BASE.parent / "orange-model-nodes"
NODE = Path(__file__).resolve().parent / "orange-personal-node"
BLOBS = Path("/var/snap/ollama/common/models/blobs")
PROFILE = {
    "14b": (
        "qwen3-14b",
        "a8cc1361f3145dc01f6d77c6c82c9116b9ffe3c97b34716fe20418455876c40e",
        13500,
        43139,
    ),
    "9b": (
        "qwen3.5-9b",
        "02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d",
        10500,
        43140,
    ),
    "0.5b": (
        "qwen2.5-0.5b",
        "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db",
        2048,
        43141,
    ),
}
LAUNCHER = "cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47"


def private(path):
    path.mkdir(mode=0o700, exist_ok=True)
    meta = path.lstat()
    if (
        path.resolve() != path
        or not stat.S_ISDIR(meta.st_mode)
        or meta.st_uid != os.getuid()
        or meta.st_mode & 0o077
    ):
        raise ValueError("需要当前账号的私有目录")


def verify(path, expected):
    if path.is_symlink() or not path.is_file():
        raise ValueError("请核对 " + path.name)
    with path.open("rb") as f:
        if hashlib.file_digest(f, "sha256").hexdigest() != expected:
            raise ValueError("文件摘要不匹配 " + path.name)


def settings(model, ip, port, gpu):
    addr = ipaddress.IPv4Address(ip)
    if str(addr) != "127.0.0.1" and not any(
        addr in ipaddress.IPv4Network(s)
        for s in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")
    ):
        raise ValueError("仅支持回环或私有局域网地址")
    name, digest, minimum, default = PROFILE[model]
    if port is None:
        port = default
    if not 1024 <= port <= 65535 or port == 43138:
        raise ValueError("请选择非特权端口，保留常驻服务的 43138 端口")
    if not gpu.startswith("GPU-") or str(uuid.UUID(gpu[4:])) != gpu[4:]:
        raise ValueError("GPU 标识无效")
    path = (
        BASE / "qwen2.5-0.5b-instruct-q4_k_m.gguf"
        if model == "0.5b"
        else BLOBS / ("sha256-" + digest)
    )
    return dict(
        bind=f"{addr}:{port}",
        allow_private_lan=not addr.is_loopback,
        model_id=name,
        model=str(path),
        executable=str(BASE / "run-llama12"),
        executable_sha256=LAUNCHER,
        nvidia=dict(uuid=gpu, min_free_mib=minimum),
    )


def main():
    parser = argparse.ArgumentParser(description="Orange Agent 私有 GPU 节点")
    parser.add_argument(
        "action",
        choices=["start", "status", "pause", "resume", "pair", "stop", "revoke"],
    )
    parser.add_argument("--model", required=True, choices=PROFILE)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int)
    parser.add_argument("--pair", action="store_true", help="生成一次性配对文件")
    parser.add_argument(
        "--pool", action="store_true", help="允许已配对客户端申请个人算力池任务"
    )
    parser.add_argument("--peer", type=uuid.UUID)
    args = parser.parse_args()
    if os.getuid() == 0:
        parser.error("请用普通账号启动")
    if (args.action == "revoke") != (args.peer is not None):
        parser.error("撤权时提供 --peer")
    if args.action != "start" and (
        args.pair or args.pool or args.port is not None or args.bind != "127.0.0.1"
    ):
        parser.error("只有 start 接受启动选项")
    os.umask(0o077)
    manifest = json.loads(NODE.with_name("release.json").read_bytes())
    verify(NODE, manifest["linux_node_sha256"])
    private(STATE)
    root = STATE / PROFILE[args.model][0]
    private(root)
    if args.action != "start":
        command = [NODE, "--control", root, args.action]
        if args.peer:
            command.append(str(args.peer))
        print("目标", root, flush=True)
        os.execv(NODE, command)
    verify(BASE / "run-llama12", LAUNCHER)
    verify(
        Path("/usr/local/lib/ollama/llama-server"),
        "234b05b2138264f8fb263c3205e85f4c290e8afe5067e280a4f6f90cdac5696b",
    )
    verify(
        Path("/usr/local/lib/ollama/cuda_v12/libggml-cuda.so"),
        "245942cf8831559b210fe2c677c9f20c309e383c22dd419cd43dd37b528679a9",
    )
    gpu = json.loads((BASE / "config.json").read_bytes())["nvidia"]["uuid"]
    config = settings(args.model, args.bind, args.port, gpu)
    # Pass the config via an anonymous file. No concurrent start may overwrite
    # a running node's configuration or the original service configuration.
    with tempfile.TemporaryFile(dir=root) as f:
        f.write(json.dumps(config).encode())
        f.seek(0)
        os.set_inheritable(f.fileno(), True)
        command = [NODE, "/proc/self/fd/" + str(f.fileno()), root]
        if args.pool:
            command.append("--pool")
        if args.pair:
            command.append("--pair")
        print(
            "个人节点",
            config["model_id"],
            config["bind"],
            "SHA-256",
            PROFILE[args.model][1],
            flush=True,
        )
        if args.pair:
            print("配对文件", root / "pair.json", flush=True)
        os.execv(NODE, command)


if __name__ == "__main__":
    main()
