"""Run the pinned build 18 client and packaged framework in a private test profile."""
import hashlib
from pathlib import Path
import subprocess
import tarfile
import tempfile
from environment import ROOT, APP

SOURCE='78ff660cef1a6182b7980f563453c8948ffe1d35'
BRIDGE='8bce280593c6f1f4f8302bdc5768e1213ee53d1dd2a402dbcae7d98ecd8ed39c'


def previous(root, env, flutter, app, phase):
    if phase not in ('seed','rollback') or root.parent!=Path('/private/tmp') or not root.name.startswith('oa-chat-test-'):
        raise RuntimeError('Expected private fixture')
    bridge=app/'Contents/Frameworks/orange_desktop_bridge.framework/Versions/A/orange_desktop_bridge'
    if bridge.resolve(strict=True)!=bridge.absolute():
        raise RuntimeError('Unexpected framework path')
    with bridge.open('rb') as stream:
        if hashlib.file_digest(stream,'sha256').hexdigest()!=BRIDGE:
            raise RuntimeError('Build 18 framework does not match the reviewed binary')
    subprocess.run(['codesign','--verify','--deep','--strict',app],check=True,timeout=45)
    target=root/'previous'
    project=target/'apps/desktop'
    args=[flutter,'--suppress-analytics','--no-version-check']
    if phase=='seed':
        target.mkdir(mode=0o700)
        inputs=['apps/desktop/'+part for part in ('pubspec.yaml','pubspec.lock','assets/notices/checks.txt','lib/src/rust')]
        with tempfile.TemporaryFile() as archive:
            subprocess.run(['git','archive','--format=tar',SOURCE,'--',*inputs],cwd=ROOT,stdout=archive,check=True)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as files:
                if not all(f.isdir() or f.isfile() for f in files):
                    raise RuntimeError('Invalid driver')
                files.extractall(target,filter='data')
        (project/'test').mkdir()
        (project/'test/legacy_test.dart').write_bytes((APP/'acceptance/resource_legacy.dart').read_bytes())
        subprocess.run([*args,'pub','get','--enforce-lockfile','--offline'],cwd=project,env=env,check=True,timeout=120)
    subprocess.run([*args,'test','--no-pub','--reporter','expanded','test/legacy_test.dart'],
                   cwd=project,env=dict(env,ORANGE_BUILD18=str(bridge),ORANGE_UPGRADE_PHASE=phase),check=True,timeout=180)
