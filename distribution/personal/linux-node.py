#!/usr/bin/env python3
"""Install the verified personal Linux test kit as a per-login user service."""
import argparse
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import uuid

ROOT = Path.home() / '.local/share/orange-personal'
STATE = ROOT / 'state'
UNIT = Path.home() / '.config/systemd/user/orange-personal.service'
PINS = {
    'node': 'd1bc8bad0c78ae0d130dc2a231625d5eca0d086b66708e070ef91c36276a3083',
    'run-llama12': 'cb1334e238035bdd5976066b9298296f3ddccbc771885fd96b8c7083a2452b47',
    'qwen2.5-0.5b-instruct-q4_k_m.gguf': '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
}
BACKEND = {
    '/usr/local/lib/ollama/llama-server': '234b05b2138264f8fb263c3205e85f4c290e8afe5067e280a4f6f90cdac5696b',
    '/usr/local/lib/ollama/cuda_v12/libggml-cuda.so': '245942cf8831559b210fe2c677c9f20c309e383c22dd419cd43dd37b528679a9',
}
SERVICE = """[Unit]
Description=Orange Agent personal GPU inference
StartLimitIntervalSec=120
StartLimitBurst=8

[Service]
Type=exec
WorkingDirectory=%h/.local/share/orange-personal
ExecStart=/usr/bin/python3 -I %h/.local/share/orange-personal/linux-node.py serve
UMask=0077
NoNewPrivileges=yes
Restart=on-failure
RestartSec=20
RestartPreventExitStatus=78
KillMode=mixed
KillSignal=SIGINT
TimeoutStopSec=60

[Install]
WantedBy=default.target
"""


def verify(path, expected):
    if path.is_symlink() or not path.is_file() or path.stat().st_nlink != 1:
        raise ValueError(f'Expected regular file: {path.name}')
    with path.open('rb') as stream:
        if hashlib.file_digest(stream, 'sha256').hexdigest() != expected:
            raise ValueError(f'Unreviewed component: {path.name}')


def validate_inputs(folder):
    for name, digest in PINS.items():
        verify(folder / name, digest)
    for name, digest in BACKEND.items():
        verify(Path(name), digest)


def config(ip, port, gpu):
    addr = ipaddress.IPv4Address(ip)
    if not any(addr in ipaddress.ip_network(n) for n in
               ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')):
        raise ValueError('Expected a private LAN address')
    if not 1024 <= port <= 65535:
        raise ValueError('Choose a fixed nonprivileged port')
    if not gpu.startswith('GPU-') or str(uuid.UUID(gpu[4:])) != gpu[4:]:
        raise ValueError('Expected a specific NVIDIA device')
    return dict(bind=f'{addr}:{port}', allow_private_lan=True,
                model=str(ROOT / 'qwen2.5-0.5b-instruct-q4_k_m.gguf'),
                executable=str(ROOT / 'run-llama12'), executable_sha256=PINS['run-llama12'],
                nvidia=dict(uuid=gpu, min_free_mib=2048))


def private(path):
    if (path.resolve() != path or not path.is_dir() or
            path.stat().st_uid != os.getuid() or path.stat().st_mode & 0o077):
        raise ValueError(f'Expected private user directory: {path}')


def opt_in(root,name):
    flag = root/('allow-'+name)
    if not flag.exists() and not flag.is_symlink():
        return []
    verify(flag, hashlib.sha256(PINS['node'].encode()).hexdigest())
    if flag.stat().st_uid != os.getuid() or flag.stat().st_mode & 0o077:
        raise ValueError('Private opt-in required')
    return ['--'+name]


def serve():
    private(ROOT)
    private(STATE)
    validate_inputs(ROOT)
    cfg = json.loads((ROOT / 'config.json').read_bytes())
    ip, port = cfg['bind'].split(':')
    if cfg != config(ip, int(port), cfg['nvidia']['uuid']):
        raise ValueError('Unrecognized node configuration')
    os.execv(ROOT / 'node', ['node', str(ROOT / 'config.json'), str(STATE), *opt_in(ROOT,'workspaces'), *opt_in(ROOT,'pool')])


def install(source, ip, port, workspaces=False,pool=False):
    if ROOT.exists() or ROOT.is_symlink() or UNIT.exists() or UNIT.is_symlink():
        raise ValueError('Existing service or state detected. Refusing replacement.')
    if len(os.fsencode(STATE / 'engine/engine.sock')) > 100:
        raise ValueError('Home path too long for private IPC')
    validate_inputs(source)
    devices = subprocess.check_output(
        ['nvidia-smi', '--query-gpu=uuid', '--format=csv,noheader'],
        text=True, timeout=15).splitlines()
    if len(devices) != 1:
        raise ValueError('The personal test kit requires one NVIDIA GPU')
    cfg = config(ip, port, devices[0])
    with socket.socket() as sock:
        sock.bind((ip, port))
    ROOT.parent.mkdir(parents=True, exist_ok=True)
    UNIT.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT.parent) as folder:
        stage = Path(folder)
        for name in PINS:
            shutil.copyfile(source / name, stage / name)
        for exe in ['node', 'run-llama12']:
            (stage / exe).chmod(0o700)
        validate_inputs(stage)
        shutil.copyfile(__file__, stage / 'linux-node.py')
        (stage / 'state').mkdir(mode=0o700)
        (stage / 'config.json').write_text(json.dumps(cfg))
        if workspaces:
            (stage/'allow-workspaces').write_text(PINS['node'])
        if pool:
            (stage/'allow-pool').write_text(PINS['node'])
        stage.rename(ROOT)
    with UNIT.open('x') as f:
        f.write(SERVICE)
    system = ['systemctl', '--user']
    subprocess.run(system + ['daemon-reload'], check=True)
    subprocess.run(system + ['enable', '--now', UNIT.name], check=True)
    for _ in range(40):
        if (STATE / 'owner.sock').is_socket():
            result = subprocess.run([ROOT/'node','--control', STATE, 'status'],
                                    capture_output=True, timeout=5)
            if result.returncode == 0:
                status = json.loads(result.stdout)
                if (status['endpoint'] == 'https://' + cfg['bind'] and
                        status['backend'] == 'nvidia-llama.cpp' and not status['quarantined']
                        and status['pool']==pool and status['workspaces']==workspaces):
                    print(status['endpoint'], status['backend'])
                    return
        time.sleep(.5)
    raise RuntimeError('Service has not confirmed readiness. Check systemctl --user status.')


if __name__ == '__main__':
    os.umask(0o077)
    if os.getuid() == 0 or sys.platform != 'linux':
        sys.exit('Run as the Linux device owner')
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest='cmd', required=True)
    inst = sub.add_parser('install')
    inst.add_argument('folder', type=Path)
    inst.add_argument('--ip', required=True)
    inst.add_argument('--port', type=int, default=43138)
    inst.add_argument('--workspaces',action='store_true',help='allow paired clients to submit import-free WebAssembly')
    inst.add_argument('--pool',action='store_true',help='enable private single-task capacity checks')
    sub.add_parser('serve')
    args = parser.parse_args()
    if args.cmd == 'install':
        install(args.folder, args.ip, args.port, args.workspaces,args.pool)
    else:
        try:
            serve()
        except (ValueError, KeyError, OSError, TypeError) as error:
            print(error, file=sys.stderr)
            sys.exit(78)
