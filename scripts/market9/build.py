"""Build the pinned 9B personal-market acceptance pair. No deployment."""
from pathlib import Path
import hashlib
import json
import os
import shutil
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from export_shared_workspace import export

BUILD = 'a729a1174e66a6bf7c0d1762457aa5bfb24d9b2e'
CACHE = ROOT / 'server/.local/g7-personal/market9'
TARGET = 'x86_64-unknown-linux-musl'
MODEL = '02d45dc1cf451ba2475ac33b301c2dd8f985abe4c182ce04a1f2f5bf0260278d'
SIZE = 5629109120
VERSION = 'qwen35-9b-q4km-text-v1'
TEST = 'input_cases::cpu_cases::pricing_cases::personal_order::gpu::one_gpu_order'
ZIG_HASH = 'b3de43be2f2a65738c11d6bba5520e3e2f75a3aadbedd4ac3640a6a107fcd593'


def sha(p):
    with p.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def adapt_tests(src):
    # Only change fixture inputs and subprocess locations in the disposable
    # export. Keep the release worker, meter, control plane and SQL unchanged.
    test = src / 'services/control-plane/tests/worker_sessions'
    pending = {}

    def edit(relative, old, new):
        path = test / relative
        text = pending.get(path) or path.read_text()
        if text.count(old) != 1:
            raise RuntimeError('Review changed fixture ' + relative)
        pending[path] = text.replace(old, new)

    edit('inputs.rs', '        "model-test"', '        "' + VERSION + '"')
    edit('inputs/cpu_cases.rs', '.tempdir_in("/private/tmp")', '.tempdir_in(std::env::temp_dir())')
    # Desktop-only fixtures share this Rust test executable. Do not embed
    # the Mac's source path in Linux binaries, even for unselected tests.
    for module in ('personal_dialogue', 'first_desktop'):
        edit(f'inputs/{module}.rs', 'env!("CARGO_MANIFEST_DIR")', '"."')
    for module, filename in [('personal_order', 'distribution/personal/trial.py'),
                             ('gpu', 'scripts/personal_gpu_trial.py')]:
        edit(f'inputs/{module}.rs',
             'std::path::Path::new(env!("CARGO_MANIFEST_DIR"))\n        .join("../../server/' + filename + '")',
             'std::path::PathBuf::from(std::env::var_os("ORANGE_WORKER_TLS_DIR").unwrap())\n'
             '        .join("' + Path(filename).name + '")')
    edit('inputs/gpu.rs', '(4096, 3072, 1024)', '(10500, 9476, 1024)')
    edit('inputs/gpu.rs', '    assert_eq!(profile.model_sha256, pin.model_sha256);',
         '    assert_eq!(profile.model_sha256, "' + MODEL + '");\n'
         '    assert_eq!(profile.model_bytes, ' + str(SIZE) + ');\n'
         '    assert_eq!(profile.model_sha256, pin.model_sha256);')
    for path, text in pending.items():
        path.write_text(text)
    return {str(path.relative_to(src)): sha(path) for path in pending}


def main():
    if not __debug__:
        raise RuntimeError('Assertions required')
    os.umask(0o077)
    zig = CACHE.parent / 'zig-aarch64-macos-0.14.1/zig'
    assert sha(zig) == ZIG_HASH and sp.check_output([zig, 'version']).strip() == b'0.14.1'
    assert sp.check_output(['rustc', '--version']).startswith(b'rustc 1.97.1 ')
    sp.run(['git', 'diff', '--quiet', BUILD, '--', 'services', 'server', 'network', 'core',
            'Cargo.toml', 'Cargo.lock', 'scripts/export_shared_workspace.py'], cwd=ROOT, check=True)
    CACHE.mkdir(mode=0o700, parents=True, exist_ok=True)
    assert CACHE.resolve() == CACHE and not CACHE.stat().st_mode & 0o077
    src = CACHE / 'source'
    stamp = CACHE / 'inputs.json'
    with tempfile.TemporaryDirectory(dir=CACHE) as scratch:
        clean = Path(scratch) / 'source'
        projected = export(clean, BUILD, 'server')
        changes = adapt_tests(clean)
        if src.exists():
            assert not src.is_symlink() and json.loads(stamp.read_bytes())['build']['commit'] == BUILD
            src.rename(Path(scratch)/'old')
        clean.rename(src)
        stamp.write_text(json.dumps(dict(build=projected, fixtures=changes), indent=2))
    cc = CACHE / 'zig-cc'
    ar = CACHE / 'zig-ar'
    cc.write_text('#!/bin/bash\nargs=()\nfor a in "$@"; do [[ "$a" = --target=x86_64-unknown-linux-musl ]] || args+=("$a"); done\n'
                  'exec "$ZIG_BIN" cc -target x86_64-linux-musl "$' + '{args[@]}"\n')
    ar.write_text('#!/bin/sh\nexec "$ZIG_BIN" ar "$@"\n')
    cc.chmod(0o700)
    ar.chmod(0o700)
    sysroot = Path(sp.check_output(['rustc','--print','sysroot'], text=True).strip())
    env = dict(os.environ, ZIG_BIN=str(zig), CARGO_NET_OFFLINE='true', CARGO_BUILD_JOBS='2',
               CARGO_INCREMENTAL='0', CARGO_PROFILE_DEV_DEBUG='0', CARGO_PROFILE_TEST_DEBUG='0',
               CARGO_TARGET_DIR=str(CACHE/'target'), ZIG_LOCAL_CACHE_DIR=str(CACHE/'zig-local'),
               ZIG_GLOBAL_CACHE_DIR=str(CACHE/'zig-global'), CC_x86_64_unknown_linux_musl=str(cc),
               AR_x86_64_unknown_linux_musl=str(ar),
               CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=str(sysroot/'lib/rustlib/aarch64-apple-darwin/bin/rust-lld'),
               CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS='-C linker-flavor=ld.lld -C strip=symbols ' +
               f'--remap-path-prefix={ROOT}=/orange --remap-path-prefix={Path.home()}=/build',
               CFLAGS_x86_64_unknown_linux_musl=f'-ffile-prefix-map={ROOT}=/orange -ffile-prefix-map={Path.home()}=/build')
    # Separate production worker build: never ship test control features.
    flags = ['--target', TARGET, '--locked', '--offline', '--message-format=json-render-diagnostics']
    for kind, args, name in [('bin', ['build','-p','orange-worker','--bin','orange-worker'], 'orange-worker'),
                             ('test', ['test','-p','orange-control-plane','--features','real-worker-tests',
                                       '--no-run','--test','worker_sessions'], 'worker_sessions')]:
        log = CACHE / (name+'.jsonl')
        with log.open('wb') as stream:
            sp.run(['cargo', *args, *flags], cwd=src, env=env, stdout=stream, check=True)
        binary, = [Path(e['executable']) for line in log.read_bytes().splitlines()
                   if (e:=json.loads(line)).get('executable') and e['target']['name']==name and kind in e['target']['kind']]
        data = binary.read_bytes()
        assert data.startswith(b'\x7fELF') and os.fsencode(Path.home()) not in data
        shutil.copyfile(binary, CACHE/name)
        print(name, len(data), sha(CACHE/name), flush=True)
    (CACHE/'build.json').write_text(json.dumps(dict(source=BUILD,tooling=sha(Path(__file__)),inputs=sha(stamp),
        worker=sha(CACHE/'orange-worker'), harness=sha(CACHE/'worker_sessions'), model=MODEL, test=TEST),indent=2))


if __name__ == '__main__':
    main()
