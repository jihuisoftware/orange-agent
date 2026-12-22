#!/usr/bin/python3
"""One short-lived pairing window for the existing personal node. Run as its owner."""
import base64
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import socket
import ssl
import stat
import subprocess
import tempfile
import time
from urllib.parse import urlsplit

ROOT = Path.home() / ".local/share/orange-personal"
STATE = ROOT / "state"
OFFER = STATE / "pair.json"
GENERAL = "74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db"
SERVICE = "_orangepair._tcp"
TTL = 300


def require(ok):
    if not ok:
        raise ValueError("Private pairing precondition failed")


def lan(address):
    ip = ipaddress.IPv4Address(address)
    return any(ip in ipaddress.ip_network(net) for net in
               ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"))


def control(command):
    return json.loads(subprocess.check_output(
        [ROOT / "node", "--control", STATE, command], timeout=5))


def available():
    s = control("status")
    require(not s["paused"] and not s["quarantined"] and s["backend"] == "nvidia-llama.cpp")
    endpoint = urlsplit(s["endpoint"])
    require(lan(endpoint.hostname) and 1024 <= endpoint.port <= 65535)
    require(s["endpoint"] == f"https://{endpoint.hostname}:{endpoint.port}")
    device = s["device"]
    model = s.get("model_sha256", GENERAL)
    require(all(re.fullmatch("[0-9a-f]{64}", x) for x in (device, model)))
    return endpoint.hostname, endpoint.port, device, model


def announce(info, port, cert):
    import dbus
    bus = dbus.SystemBus()
    service = "org.freedesktop.Avahi"
    server = dbus.Interface(bus.get_object(service, "/"), service + ".Server")
    group = dbus.Interface(bus.get_object(service, server.EntryGroupNew()), service + ".EntryGroup")
    host, target, device, model = info
    fields = dict(v="1", target=str(target), device=device, model=model, ip=host)
    data = base64.b64encode(cert).decode("ascii")
    require(100 <= len(data) <= 900)
    for pos in range(0, len(data), 220):
        fields["c" + str(pos // 220)] = data[pos:pos+220]
    txt = [dbus.ByteArray((k + "=" + v).encode("ascii")) for k, v in fields.items()]
    # Publish only on the interface associated with the node's private address.
    interfaces = json.loads(subprocess.check_output(["/usr/sbin/ip", "-j", "-4", "addr"], timeout=3))
    index, = [row["ifindex"] for row in interfaces if any(
        item.get("local") == host for item in row["addr_info"])]
    group.AddService(index, 0, dbus.UInt32(0), "Orange-" + device[:12], SERVICE, "", "",
                     dbus.UInt16(port), dbus.Array(txt, signature="ay"))
    group.Commit()
    for _ in range(30):
        state = group.GetState()
        if state == 2:
            return group
        require(state in (0, 1))
        time.sleep(.1)
    raise TimeoutError("Discovery unavailable")


def credentials(folder, host):
    key, pem = folder / "server.key", folder / "server.pem"
    subprocess.run(["/usr/bin/openssl", "req", "-x509", "-nodes", "-newkey", "ec",
                    "-pkeyopt", "ec_paramgen_curve:prime256v1", "-days", "1",
                    "-subj", "/CN=Orange-Pair", "-addext", "subjectAltName=IP:" + host,
                    "-addext", "basicConstraints=critical,CA:FALSE", "-addext", "keyUsage=critical,digitalSignature",
                    "-addext", "extendedKeyUsage=serverAuth",
                    "-keyout", key, "-out", pem], check=True, timeout=10, stderr=subprocess.DEVNULL)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_3
    tls.load_cert_chain(pem, key)
    cert = ssl.PEM_cert_to_DER_cert(pem.read_text())
    return tls, cert


def approve(ip, label, seconds):
    prompt = (f"来自 {ip} 的设备请求与本机配对。\n\n"
              f"仅当你的 Mac 正在显示 {label} 时同意。\n"
              "允许建立设备连接，不开放文件或自动提交任务。")
    result = subprocess.run(["/usr/bin/zenity", "--question", "--no-markup",
                             "--title=Orange Agent", "--text", prompt, "--default-cancel",
                             "--ok-label=同意", "--cancel-label=拒绝", "--timeout=" + str(seconds)],
                            timeout=seconds + 2)
    return result.returncode == 0


def issue(info):
    require(not os.path.lexists(OFFER) and available() == info)
    receipt = control("pair")
    require(receipt.get("file") == "pair.json")
    with os.fdopen(os.open(OFFER, os.O_RDONLY | os.O_NOFOLLOW), "rb") as stream:
        meta = os.fstat(stream.fileno())
        require(stat.S_ISREG(meta.st_mode) and meta.st_uid == os.getuid() and
                not meta.st_mode & 0o077 and meta.st_nlink == 1 and meta.st_size <= 20000)
        offer = json.load(stream)
        ip, port, device, model = info
        require(offer["device"] == device and offer["endpoint"] == f"https://{ip}:{port}" and
                offer["backend"] == "nvidia-llama.cpp" and offer.get("model_sha256", GENERAL) == model and
                offer["expires"] == receipt["expires"] and time.time() < offer["expires"] <= time.time()+601)
        require(os.path.samestat(meta, OFFER.lstat()))
        # The node stores a one-use verifier. Do not leave a plaintext copy on disk.
        OFFER.unlink()
    return json.dumps(offer, separators=(",", ":")).encode("ascii") + b"\n"


def handle(channel, ip, info, fingerprint, deadline):
    channel.settimeout(4)
    with channel.makefile("rb") as stream:
        match = re.fullmatch(rb"ORANGE-PAIR/1 ([0-9a-f]{16})\n", stream.readline(64))
    require(match)
    label = fingerprint + "-" + match[1].decode("ascii")[:6].upper()
    seconds = min(45, int(deadline - time.monotonic()))
    require(seconds > 0)
    if not approve(ip, label, seconds) or time.monotonic() >= deadline:
        channel.sendall(b"DENIED\n")
        return
    channel.sendall(issue(info))


def notify(message):
    try:
        import dbus
        obj = dbus.SessionBus().get_object("org.freedesktop.Notifications", "/org/freedesktop/Notifications")
        dbus.Interface(obj, "org.freedesktop.Notifications").Notify(
            "Orange Agent", 0, "network-wireless", "Orange Agent 配对", message, [], {}, 6000, timeout=2)
    except Exception:
        print(message, flush=True)


def main():
    os.umask(0o077)
    require(os.geteuid() != 0 and (os.environ.get("DISPLAY") or os.environ.get("WAYLAND_DISPLAY")))
    for path in (ROOT, STATE):
        require(path.resolve() == path and path.is_dir() and path.stat().st_uid == os.getuid()
                and not path.stat().st_mode & 0o077)
    # One window per owner. Another launch must not invalidate a pending request.
    lock = os.open(ROOT, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    require(not os.path.lexists(OFFER))
    info = available()
    with tempfile.TemporaryDirectory(prefix="orange-pair-") as tmp, socket.socket() as listener:
        context, cert = credentials(Path(tmp), info[0])
        fingerprint = hashlib.sha256(cert).hexdigest()[:12].upper()
        listener.bind((info[0], 0))
        listener.listen(3)
        group = announce(info, listener.getsockname()[1], cert)
        deadline = time.monotonic() + TTL
        notify("已开启附近配对。请在 Mac 自有设备中请求连接，五分钟内有效。")
        try:
            for _ in range(12):
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return
                listener.settimeout(remaining)
                try:
                    raw, (ip, _) = listener.accept()
                except TimeoutError:
                    return
                with raw:
                    if not lan(ip):
                        continue
                    raw.settimeout(4)
                    try:
                        channel = context.wrap_socket(raw, server_side=True)
                    except (OSError, ssl.SSLError):
                        continue
                    with channel:
                        listener.close()
                        handle(channel, ip, info, fingerprint, deadline)
                        return
        finally:
            group.Free()


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt):
        notify("无法打开或完成配对。请检查节点、桌面会话、重复窗口及未使用的配对文件。")
        raise SystemExit(1)
