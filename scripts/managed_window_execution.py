"""Compile native assets in the fixture checkout and retain output from deadline failures."""
import hashlib
import json
import os
import signal
import subprocess
import tempfile


def command(argv, app, environment, timeout):
    with tempfile.TemporaryFile(mode="w+b") as capture:
        child=subprocess.Popen(argv,cwd=app,env=environment,stdout=capture,stderr=subprocess.STDOUT,start_new_session=True)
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
            capture.seek(0)
            print(capture.read().decode(errors="replace"),flush=True)
            raise
        capture.seek(0)
        text=capture.read().decode(errors="replace")
    print(text,flush=True)
    if code:raise subprocess.CalledProcessError(code,argv)
    return text


def prepare(flutter,app,environment,producer):
    command([flutter,"--suppress-analytics","--no-version-check","build","macos","--debug","--no-pub"],app,environment,1800)
    products=app/"build/macos/Build/Products/Debug"
    built,=products.glob("*.app")
    manifest=json.loads((built/"Contents/Resources/OrangeModelService/manifest.json").read_bytes())
    assert manifest["runtime_commit"]==producer and manifest["test_model_included"]
    binary,=(built/"Contents/MacOS").glob("*")
    with binary.open("rb") as source:
        digest=hashlib.file_digest(source,"sha256").hexdigest()
    print(json.dumps(dict(native_window_prebuilt=True,runtime_commit=producer,debug_app_sha256=digest,ui_deadline_seconds=900)),flush=True)
