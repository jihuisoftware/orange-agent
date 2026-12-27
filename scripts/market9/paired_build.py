"""Build just the Linux User API and its offline meter inspector for the Mac-to-GPU test."""
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from build import BUILD, CACHE, ROOT, TARGET, ZIG_HASH, export, sha

PAIR = CACHE/'paired'
RELEASE = '32cc8eda93f772b6234272d2d4f33160fcace64d'


def verified_sources():
    assert __debug__
    for revision in (BUILD, RELEASE):
        sp.run(['git','merge-base','--is-ancestor',revision,'HEAD'],cwd=ROOT,check=True)
    sp.run(['git','diff','--quiet',BUILD,'--','core','services','server','network',
            'Cargo.toml','Cargo.lock','scripts/export_shared_workspace.py'],cwd=ROOT,check=True)
    sp.run(['git','diff','--quiet',RELEASE,'--','apps/desktop/apps/desktop/lib',
            'apps/desktop/crates','apps/desktop/config'],cwd=ROOT,check=True)


def main():
    os.umask(0o077)
    verified_sources()
    PAIR.mkdir(parents=True, mode=0o700, exist_ok=True)
    assert PAIR.resolve()==PAIR and PAIR.stat().st_mode&0o077==0
    zig = CACHE.parent/'zig-aarch64-macos-0.14.1/zig'
    assert sha(zig)==ZIG_HASH and sp.check_output([zig,'version']).strip()==b'0.14.1'
    assert sp.check_output(['rustc','--version']).startswith(b'rustc 1.97.1 ')
    sysroot = Path(sp.check_output(['rustc','--print','sysroot'],text=True).strip())
    cc,ar = PAIR/'cc',PAIR/'ar'
    cc.write_text('#!/bin/bash\nargs=()\nfor a in "$@"; do [[ "$a" = --target=x86_64-unknown-linux-musl ]] || args+=("$a"); done\n'
                  'exec "$ZIG_BIN" cc -target x86_64-linux-musl "$'+'{args[@]}"\n')
    ar.write_text('#!/bin/sh\nexec "$ZIG_BIN" ar "$@"\n')
    cc.chmod(0o700)
    ar.chmod(0o700)
    env = dict(PATH=os.environ['PATH'], HOME=str(Path.home()), TMPDIR=str(PAIR), RUSTUP_TOOLCHAIN='1.97.1',
               ZIG_BIN=str(zig), CARGO_NET_OFFLINE='true', CARGO_BUILD_JOBS='2',
               CARGO_INCREMENTAL='0', CARGO_PROFILE_DEV_DEBUG='0', CARGO_TARGET_DIR=str(PAIR/'target'),
               ZIG_LOCAL_CACHE_DIR=str(PAIR/'local'), ZIG_GLOBAL_CACHE_DIR=str(PAIR/'global'),
               CC_x86_64_unknown_linux_musl=str(cc), AR_x86_64_unknown_linux_musl=str(ar),
               CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=str(sysroot/'lib/rustlib/aarch64-apple-darwin/bin/rust-lld'),
               CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_RUSTFLAGS='-C linker-flavor=ld.lld -C strip=symbols ' +
               f'--remap-path-prefix={ROOT}=/orange --remap-path-prefix={Path.home()}=/build',
               CFLAGS_x86_64_unknown_linux_musl=f'-ffile-prefix-map={ROOT}=/orange -ffile-prefix-map={Path.home()}=/build')
    with tempfile.TemporaryDirectory(dir=PAIR) as folder:
        src=Path(folder)/'source'
        projected=export(src,BUILD,'server')
        target=PAIR/'target'/TARGET/'debug'
        def compile_target(flag,name,binary):
            sp.run(['cargo','build','--locked','--offline','--target',TARGET,
                    '-p','orange-control-plane',flag,name],cwd=src,env=env,check=True)
            data=binary.read_bytes()
            assert data[:4]==b'\x7fELF' and os.fsencode(Path.home()) not in data
            (PAIR/name).write_bytes(data)
            return sha(PAIR/name)
        # Build the unmodified service before adding an example to the temporary tree.
        api=compile_target('--bin','orange-user-api',target/'orange-user-api')
        example = src/'services/control-plane/examples/meter_receipt.rs'
        example.parent.mkdir(exist_ok=True)
        with example.open('xb') as f:
            f.write((HERE/'meter_receipt.rs').read_bytes())
        helper=compile_target('--example','meter_receipt',target/'examples/meter_receipt')
        report=dict(source=BUILD, desktop=RELEASE, projected=projected, api=api, meter=helper,
                    inspector=sha(example), builder=sha(Path(__file__)))
        (PAIR/'build.json').write_text(json.dumps(report,indent=2))
        print('Verified native sources',api,helper)


if __name__=='__main__':
    main()
