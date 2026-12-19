#!/usr/bin/python3
"""Run alongside nearby-pair.py or pass its SHA-256 and pipe the exact file on stdin."""
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

def install():
    os.umask(0o077)
    if not __debug__ or os.geteuid() == 0:
        raise SystemExit("Run as the desktop user")
    home = Path.home()
    if not re.fullmatch(r"/home/[a-zA-Z0-9_.-]+", str(home)) or home.resolve() != home:
        raise SystemExit("Use a standard private home directory")
    if len(sys.argv) == 2:
        raw = sys.stdin.buffer.read(65536)
        if hashlib.sha256(raw).hexdigest() != sys.argv[1]:
            raise SystemExit("Check the helper archive")
    else:
        raw = Path(__file__).with_name("nearby-pair.py").read_bytes()
    compile(raw, "nearby-pair.py", "exec")
    directory = home / ".local/share/orange-agent-pair"
    menu = home / ".local/share/applications"
    for path in (directory, menu):
        if path.resolve() != path:
            raise SystemExit("Linked directory")
        path.mkdir(mode=0o700, parents=True, exist_ok=True)
        if path.stat().st_uid != os.getuid() or path.stat().st_mode & 0o022:
            raise SystemExit("Unsafe directory permissions")
    script = directory / "nearby-pair.py"
    launcher = menu / "orange-agent-pair.desktop"
    entry = f"""[Desktop Entry]
Type=Application
Name=Orange Agent 配对
Comment=五分钟内接收一次附近设备配对请求
Exec=/usr/bin/python3 -I {script}
Icon=network-wireless
Categories=Network;
Terminal=false
StartupNotify=false
""".encode()
    for path, data in ((script,raw),(launcher,entry)):
        if os.path.lexists(path) and (path.is_symlink() or not path.is_file()
                or path.stat().st_uid != os.getuid() or path.read_bytes()!=data):
            raise SystemExit("Existing installation differs. Refusing replacement.")
    with tempfile.TemporaryDirectory(dir=directory) as tmp:
        stage = Path(tmp)/"nearby-pair.py"
        stage.write_bytes(raw)
        subprocess.run(["/usr/bin/python3","-I","-c",
            "import dbus, runpy; m=runpy.run_path("+repr(str(stage))+"); m['available']()"],
            timeout=10,check=True)
        desktop = Path(tmp)/launcher.name
        desktop.write_bytes(entry)
        subprocess.run(["/usr/bin/desktop-file-validate", desktop], check=True, timeout=5)
        for path, data in ((script,raw),(launcher,entry)):
            if not path.exists():
                temp=Path(tmp)/path.name
                temp.write_bytes(data)
                temp.chmod(0o700 if path==script else 0o600)
                os.link(temp,path)
    print("PASS personal menu installed",hashlib.sha256(raw).hexdigest())

if __name__ == "__main__":
    install()
