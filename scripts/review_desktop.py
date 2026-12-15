"""Real private TLS and Rust bridge. Browser identity is a fixture in the disposable trial only."""
from pathlib import Path
import runpy
import subprocess
import sys

ROOT=Path(__file__).resolve().parents[1]
work=Path(sys.argv[1]).resolve(strict=True)
port=int(sys.argv[2])
desktop=Path(sys.argv[3]).resolve(strict=True)
bridge=Path(sys.argv[4]).resolve(strict=True)
if work.parent!=Path('/private/tmp') or not work.name.startswith('oa-dialogue-') or work.stat().st_mode&0o077:
    raise RuntimeError('Expected a new private test profile')
tls=work/'tls'
subprocess.run([sys.executable,'-B',desktop/'scripts/prepare-personal-account-dev-tls.py','--output',tls],check=True)
env,tools=runpy.run_path(str(desktop/'scripts/environment.py'))['tool_environment']()
env.update(ORANGE_DIALOGUE_DIR=str(work),ORANGE_DIALOGUE_LIB=str(bridge),CARGO_NET_OFFLINE='true',CARGO_INCREMENTAL='0',CARGO_PROFILE_DEV_DEBUG='0',CARGO_BUILD_JOBS='3')
with runpy.run_path(str(ROOT/'distribution/personal/job-ingress.py'))['running'](tls,port):
    subprocess.run([tools['flutter'],'--suppress-analytics','--no-version-check','test','--no-pub',
                    '--reporter','expanded','acceptance/delivery_dialogue_test.dart'],
                   cwd=desktop/'apps/desktop',env=env,check=True,timeout=300)
