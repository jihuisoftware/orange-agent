"""Real private TLS and Rust bridge. Browser identity is a fixture in the disposable trial only."""
from pathlib import Path
import runpy
import os
import shutil
import tomllib
import shlex
import signal
import subprocess
import sys

ROOT=Path(__file__).resolve().parents[1]
work=Path(sys.argv[1]).resolve(strict=True)
port=int(sys.argv[2])
desktop=Path(sys.argv[3]).resolve(strict=True)
bridge=Path(sys.argv[4]).resolve(strict=True)
if work.parent!=Path('/private/tmp') or not work.name.startswith('oa-dialogue-') or work.stat().st_mode&0o077:
    raise RuntimeError('Expected a new private test profile')
order=len(sys.argv)==6 and sys.argv[5]=='first-order'
tls=work/'tls'
subprocess.run([sys.executable,'-B',desktop/'scripts/prepare-personal-account-dev-tls.py','--output',tls],check=True)
env,tools=runpy.run_path(str(desktop/'scripts/environment.py'))['tool_environment']()
env.update(ORANGE_DIALOGUE_DIR=str(work),ORANGE_DIALOGUE_LIB=str(bridge),CARGO_NET_OFFLINE='true',CARGO_INCREMENTAL='0',CARGO_PROFILE_DEV_DEBUG='0',CARGO_BUILD_JOBS='3')
case='acceptance/personal_first_order_test.dart' if order else 'acceptance/delivery_dialogue_test.dart'
if len(sys.argv)==6 and sys.argv[5] in ('voucher','independent'):
    case='acceptance/personal_voucher_order_test.dart'
    env['ORANGE_USD_SANDBOX']='independent' if sys.argv[5]=='independent' else '1'
with runpy.run_path(str(ROOT/'distribution/personal/job-ingress.py'))['running'](tls,port):
    if order:
        import http.client
        import ssl
        context=ssl.create_default_context(cafile=str(tls/"ca.pem"))
        for path,method,expected in [('search','GET',405),('match','GET',405),('match','DELETE',405),('check','GET',405),('check','POST',401),('match/other','POST',404),('review','GET',405),('status','POST',405),('other','GET',404)]:
            conn=http.client.HTTPSConnection('127.0.0.1',43122,context=context,timeout=5)
            try:
                conn.request(method,'/network/v1/offers/'+path)
                assert conn.getresponse().status==expected
            finally:
                conn.close()
    # Native asset hooks discard RUSTUP_TOOLCHAIN. Forward only this
    # checkout's verified pin so rustup never tries a remote channel sync.
    tool=shutil.which("rustup",path=env["PATH"])
    pin=tomllib.loads((desktop/"crates/desktop-bridge/rust-toolchain.toml").read_text())["toolchain"]["channel"]
    if not tool or subprocess.run([tool,"which","--toolchain",pin,"cargo"],stdout=subprocess.DEVNULL).returncode:
        raise RuntimeError("Missing pinned toolchain")
    shim=work/"tools"
    shim.mkdir(mode=0o700)
    wrapper=shim/"rustup"
    wrapper.write_text("#!/bin/sh\nexport CARGO_NET_OFFLINE=true RUSTUP_TOOLCHAIN="+shlex.quote(pin)+"\nexec "+shlex.quote(tool)+' "$@"\n')
    wrapper.chmod(0o700)
    env.update(PATH=str(shim)+os.pathsep+env["PATH"],RUSTUP_TOOLCHAIN=pin)
    command=[tools['flutter'],'--suppress-analytics','--no-version-check','test','--no-pub',
                    '--reporter','expanded',case]
    with subprocess.Popen(command,cwd=desktop/'apps/desktop',env=env,start_new_session=True) as flutter:
        try:
            if flutter.wait(timeout=270):
                raise RuntimeError('Flutter acceptance failed')
        finally:
            if flutter.poll() is None:
                os.killpg(flutter.pid,signal.SIGTERM)
                try:
                    flutter.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    os.killpg(flutter.pid,signal.SIGKILL)
                    flutter.wait(timeout=5)
