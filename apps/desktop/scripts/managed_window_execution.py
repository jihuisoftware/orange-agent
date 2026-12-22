"""Compile native assets in the fixture checkout and retain output from deadline failures."""
import hashlib
import json
import os
import plistlib
from pathlib import Path
import signal
import subprocess
import tempfile
import threading
import sys


def command(argv, app, environment, timeout):
    with tempfile.TemporaryFile(mode="w+b") as capture:
        child=subprocess.Popen(argv,cwd=app,env=environment,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,start_new_session=True)
        def relay():
            with child.stdout as source:
                while block:=source.read1(65536):
                    capture.write(block)
                    sys.stdout.buffer.write(block)
                    sys.stdout.buffer.flush()
        reader=threading.Thread(target=relay,daemon=True);reader.start()
        try:
            code=child.wait(timeout=timeout)
        except BaseException:
            try:
                os.killpg(child.pid,signal.SIGTERM)
                try:
                    child.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    pass
                try:
                    os.killpg(child.pid,signal.SIGKILL)
                except ProcessLookupError:
                    pass
            except ProcessLookupError:
                pass
            child.wait()
            reader.join(timeout=5)
            raise
        reader.join(timeout=10)
        if reader.is_alive():raise RuntimeError("Native test output did not close")
        capture.seek(0)
        text=capture.read().decode(errors="replace")
    if code:raise subprocess.CalledProcessError(code,argv)
    return text


def prepare(flutter,app,environment,producer):
    command([flutter,"--suppress-analytics","--no-version-check","build","macos","--debug","--no-pub"],app,environment,1800)
    products=app/"build/macos/Build/Products/Debug"
    built,=products.glob("*.app")
    manifest=json.loads((built/"Contents/Resources/OrangeModelService/manifest.json").read_bytes())
    assert manifest["runtime_commit"]==producer and manifest["test_model_included"]
    with (built/"Contents/Info.plist").open("rb") as f:
        executable=plistlib.load(f)["CFBundleExecutable"]
    if not isinstance(executable,str) or not executable or Path(executable).name!=executable:
        raise ValueError("Invalid macOS application executable name")
    binary=built/"Contents/MacOS"/executable
    if binary.is_symlink() or not binary.is_file() or not os.access(binary,os.X_OK):
        raise ValueError("Missing declared macOS application executable")
    with binary.open("rb") as source:
        digest=hashlib.file_digest(source,"sha256").hexdigest()
    print(json.dumps(dict(native_window_prebuilt=True,runtime_commit=producer,debug_app_sha256=digest,ui_deadline_seconds=900)),flush=True)
