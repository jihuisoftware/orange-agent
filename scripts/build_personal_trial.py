#!/usr/bin/env python3.12
"""Build and probe a local Codex-enabled development app and its paired project kit."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from package_personal_mac import (
    ROOT, DESK, atomic, copy, desktop_version, digest, export, output,
    project_kit, require, run, signed_helper,
)
from bridge_surface import verify_locked_bridge
from environment import APP, tool_environment


def source():
    inputs = ('apps/desktop', 'core', 'network', 'engines', 'Cargo.toml', 'Cargo.lock',
              'scripts/build_personal_trial.py', 'scripts/package_personal_mac.py',
              'scripts/engine.py', 'scripts/personal_version.py', 'scripts/export_shared_workspace.py')
    require(not output('git', 'status', '--porcelain', '--', *inputs, cwd=ROOT),
            'Commit the trial inputs before building')
    return output('git', 'rev-parse', 'HEAD', cwd=ROOT)


def main():
    require(sys.platform == 'darwin' and os.uname().machine == 'arm64' and __debug__,
            'Requires Apple Silicon macOS and assertions')
    os.umask(0o077)
    commit = source()
    verify_locked_bridge(DESK, APP)
    env, tools = tool_environment()
    for name in list(env):
        if name.startswith(('ORANGE_', 'CODEX_')) or name == 'CARGO_TARGET_DIR':
            del env[name]
    env.update(CARGO_NET_OFFLINE='true', CARGO_BUILD_JOBS='2', CARGO_INCREMENTAL='0',
               RUSTUP_TOOLCHAIN='1.98.1', PUB_OFFLINE='true', FLUTTER_MACOS_ARM64_ONLY='1')
    folder = APP/'build/macos'
    folder.mkdir(parents=True, exist_ok=True)
    require(folder.resolve() == folder, 'Unexpected build directory')
    trial = Path(tempfile.mkdtemp(dir=folder, prefix='Trial-'+commit[:8]+'-'))
    print('Trial directory', trial, flush=True)
    with tempfile.TemporaryDirectory(prefix='oa-trial-', dir='/private/tmp') as work:
        scratch = Path(work)
        helper, notices, engine = signed_helper(scratch)
        env['ORANGE_CODEX_BUILD_SHA256'] = engine['sha256']
        tree = scratch/'source'
        export(tree, commit, 'desktop')
        epoch = output('git', 'show', '-s', '--format=%ct', commit, cwd=ROOT)
        pins = project_kit(trial/'Orange-Project', DESK, tree, epoch)
        run('shasum', '-a', '256', '-c', 'PROGRAMS.sha256', cwd=trial/'Orange-Project',
            stdout=subprocess.DEVNULL)
        # Native Assets may reuse an Orange-only library if just the process
        # environment changed. Supply the verified pin as a hook input in a
        # clean checkout, without changing the normal development profile.
        desk = tree/'apps/desktop'
        checkout_app = desk/'apps/desktop'
        local = desk/'.local'
        local.mkdir()
        for name in ('pub-cache', 'model-bundle'):
            copy(DESK/'.local'/name, local/name)
        (local/'embedded-codex.sha256').write_text(engine['sha256']+'\n')
        env.update(PUB_CACHE=str(local/'pub-cache'), XDG_CONFIG_HOME=str(local/'flutter-config'))
        for args in (['pub', 'get', '--enforce-lockfile', '--offline'],
                     ['build', 'macos', '--debug', '--no-pub', '--target=lib/main.dart',
                      '--dart-define=ORANGE_CODEX_PREVIEW=true']):
            run(tools['flutter'], '--no-version-check', '--suppress-analytics', *args,
                env=env, cwd=checkout_app, timeout=1800)
        product, = (checkout_app/'build/macos/Build/Products/Debug').glob('*.app')
        app = trial/'Debug/orange_desktop.app'
        app.parent.mkdir()
        copy(product, app)
        contents = app/'Contents'
        copy(helper, contents/'Helpers/codex')
        (contents/'Resources/Licenses').mkdir(exist_ok=True)
        copy(notices, contents/'Resources/Licenses/Codex')
        atomic(contents/'Resources/Licenses/Codex/embedded.json', engine)
        info = contents/'Info.plist'
        meta = plistlib.loads(info.read_bytes())
        version = meta['CFBundleShortVersionString']+'+'+meta['CFBundleVersion']
        require(version == desktop_version(), 'Trial version mismatch')
        meta.update(pins)
        info.write_bytes(plistlib.dumps(meta))
        run('codesign', '--force', '--sign', '-', '--timestamp=none', '--entitlements',
            APP/'macos/Runner/DebugProfile.entitlements', app)
        run('codesign', '--verify', '--deep', '--strict', app)
        exe = contents/'MacOS'/meta['CFBundleExecutable']
        clean = dict(PATH='/usr/bin:/bin', HOME=os.environ['HOME'])
        probe = json.loads(subprocess.check_output([exe, '--verify-installation'], env=clean, timeout=30))
        lock = json.loads((DESK/'config/generated-bridge.lock.json').read_bytes())
        require(probe['bridge_content_hash'] == int(lock['content_hash']) and
                probe['bundle_id'] == meta['CFBundleIdentifier'], 'Wrong bridge')
        answer = subprocess.check_output([exe], env=dict(clean, ORANGE_AGENT_VERIFY_ENGINE='1'),
                                         cwd='/private/tmp', timeout=70, text=True)
        policy = (ROOT/'core/agent-adapter/src/profile.toml').read_bytes()
        profile = 'codex.text.v1.'+hashlib.sha256(engine['sha256'].encode()+policy).hexdigest()
        require(re.search(r'ORANGE_ENGINE_VERIFIED '+re.escape(profile)+r'\b', answer) and
                digest(contents/'Helpers/codex') == engine['sha256'], 'Embedded engine mismatch')
        require(source() == commit, 'Trial sources changed')
        atomic(trial/'trial.json', dict(source=commit, version=version, bridge=probe,
               engine=engine, profile=profile, project=pins, development_only=True))
        print('PASS signed trial, locked Codex and standalone project kit', app)


if __name__ == '__main__':
    main()
