"""Keep private build locations out of the personal desktop's native programs."""
import os
from pathlib import Path
import shlex


def bind_sources(env, cargo, tree, label, *, external_target=None):
    """Set Cargo flags without shell splitting paths or inheriting extra wrappers."""
    cache = Path(env.get('CARGO_HOME', Path.home()/'.cargo')).resolve()
    tools = cargo.parent.parent.resolve()
    paths = [(cache, '/cargo'), (tools, '/toolchain'), (tree.resolve(), label)]
    if external_target is not None:
        paths.append((external_target.resolve(), '/orange-target'))
    if any('\x1f' in str(path) for path, _ in paths):
        raise ValueError('Unsupported build path')
    rust = [f'--remap-path-prefix={path}={name}' for path, name in paths]
    cc = shlex.join([f'-ffile-prefix-map={tree.resolve()}={label}', f'-ffile-prefix-map={cache}=/cargo'])
    env.update(CARGO_ENCODED_RUSTFLAGS='\x1f'.join(rust), CFLAGS=cc, CXXFLAGS=cc)
    for key in ('RUSTFLAGS', 'RUSTC', 'RUSTC_WRAPPER', 'RUSTC_WORKSPACE_WRAPPER'):
        env.pop(key, None)


def reject_private_paths(binary, *build_roots):
    cache = Path(os.environ.get('CARGO_HOME', Path.home()/'.cargo'))
    for path in (Path.home(), cache, *build_roots):
        if any(os.fsencode(prefix)+b'/' in binary for prefix in {path.absolute(), path.resolve()}):
            raise ValueError('Native program embeds a private build location')


if __name__ == '__main__':
    # Flutter's hooks runner does not forward arbitrary Cargo environment
    # variables. Recompute only the compiler mappings inside the native hook.
    import json
    import shutil
    import subprocess
    import sys

    if sys.argv[1:] != ['--native-environment']:
        raise SystemExit('Expected --native-environment')
    desktop = Path(__file__).resolve().parents[1]
    channel = json.loads((desktop/'config/bridge-tools.lock.json').read_bytes())['rust']
    rustup = shutil.which('rustup') or '/opt/homebrew/opt/rustup/bin/rustup'
    cargo = Path(subprocess.check_output(
        [rustup, 'which', '--toolchain', channel, 'cargo'], text=True).strip())
    flags = {}
    bind_sources(flags, cargo, desktop.parents[1], '/orange-workspace')
    print(json.dumps(flags))
