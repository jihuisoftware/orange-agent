#!/usr/bin/env python3
"""Prepare explicitly supplied fixed CPU backend plus independently built Runtime helper.

No sibling worktree lookup, downloads, production signing or public distribution.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
from environment import tool_environment
from model_bundle import ROOT, STAGED, binary_info, catalog, current_runtime, digest, regular, safe_name, verify_bundle
from rust_release_paths import bind_sources, reject_private_paths


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--backend', type=Path, required=True)
    parser.add_argument('--build-manifest', type=Path, required=True)
    parser.add_argument('--backend-checkout', type=Path, required=True)
    parser.add_argument('--test-model', type=Path)
    parser.add_argument('--distribution', action='store_true',
                        help='Require the pinned path-clean backend and a weight-free development bundle')
    args = parser.parse_args()
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        raise RuntimeError('This preparer certifies only the available macOS ARM64 target')
    subprocess.run([sys.executable, str(ROOT / 'scripts/import-runtime.py'), '--verify'], check=True)
    approved = catalog()
    runtime = current_runtime()
    regular(args.backend); regular(args.build_manifest)
    build = json.loads(args.build_manifest.read_text())
    if build['backend_commit'] != approved['backend']['commit'] or build['gpu_enabled'] is not False or digest(args.backend) != build['executable_sha256']:
        raise RuntimeError('Fixed CPU backend build evidence does not match artifact')
    if args.distribution:
        pin = json.loads((ROOT/'config/packaged-backend.lock.json').read_bytes())
        if args.test_model or build != pin or build['target'] != 'llama-server':
            raise RuntimeError('Distribution uses a separate pinned binary with no model')
        reject_private_paths(args.backend.read_bytes(),ROOT.parents[1])
    commit = approved['backend']['commit']
    subprocess.run(['git', '-C', str(args.backend_checkout), 'cat-file', '-e', commit + '^{commit}'], check=True)
    environment, tools = tool_environment()
    environment['CARGO_TARGET_DIR'] = str(ROOT / 'target')
    if args.distribution:
        bind_sources(environment,tools['cargo'],ROOT.parents[1],'/orange-workspace')
        environment.update(CARGO_PROFILE_DEV_DEBUG='0', CARGO_INCREMENTAL='0', ZERO_AR_DATE='1')
    subprocess.run([str(tools['cargo']), 'build', '--manifest-path', str(ROOT.parents[1] / 'Cargo.toml'), '-p', 'orange-model-runtime', '--bin', 'orange-model-host', '--locked', '--offline'], env=environment, check=True)
    host = ROOT / 'target/debug/orange-model-host'
    if args.distribution:
        reject_private_paths(host.read_bytes(), ROOT.parents[1], tools['cargo'].parent.parent)
    STAGED.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='model-bundle-stage-', dir=STAGED.parent) as temporary:
        stage = Path(temporary) / 'payload'
        stage.mkdir(mode=0o700)
        inputs = {'orange-model-host': host, 'llama-server': args.backend}
        originals = {name: digest(source) for name, source in inputs.items()}
        for name, source in inputs.items():
            # Cargo may hard-link its own output into debug/. Copy immutable
            # bytes, then verify the copy before signing; bundle files are nlink1.
            regular(source, allow_hardlinks=name == 'orange-model-host')
            target = stage / name
            shutil.copyfile(source, target); target.chmod(0o755)
            if digest(target) != originals[name]:
                raise RuntimeError('Build artifact changed during copy')
            subprocess.run(['codesign', '--force', '--sign', '-', '--entitlements', str(ROOT / 'config/model-helper.entitlements'), str(target)], check=True)
        names = subprocess.check_output(['git', '-C', str(args.backend_checkout), 'ls-tree', '-rz', '--name-only', commit]).split(b'\0')
        licenses = []
        for raw in filter(None, names):
            name = raw.decode('utf-8')
            if not Path(name).name.upper().startswith(('LICENSE', 'COPYING', 'NOTICE')):
                continue
            safe_name(name)
            data = subprocess.check_output(['git', '-C', str(args.backend_checkout), 'show', commit + ':' + name])
            relative = 'licenses/llama.cpp/' + name
            path = stage / relative; path.parent.mkdir(parents=True, exist_ok=True); path.write_bytes(data)
            licenses.append(relative)
        if 'licenses/llama.cpp/LICENSE' not in licenses:
            raise RuntimeError('Pinned backend license missing')
        if args.test_model:
            regular(args.test_model)
            if args.test_model.stat().st_size != approved['model']['bytes'] or digest(args.test_model) != approved['model']['sha256']:
                raise RuntimeError('Explicit test model differs from fixed catalog')
            shutil.copyfile(args.test_model, stage / 'test-model.gguf')
        binaries = {name: binary_info(stage / name) for name in inputs}
        minimum = max((item['minimum_macos'] for item in binaries.values()), key=lambda value: tuple(map(int, value.split('.'))))
        files = {path.relative_to(stage).as_posix(): {'sha256': digest(path), 'bytes': path.stat().st_size, 'executable': path.name in inputs} for path in sorted(stage.rglob('*')) if path.is_file()}
        manifest = {'schema': 'orange-model-service-bundle-v1', 'platform': 'macos-arm64', 'development_only': True, 'cpu_only': True,
                    'runtime_commit': runtime['origin_commit'], 'backend_commit': commit, 'backend_source_tree_sha256': build['source_tree_sha256'],
                    'model': approved['model'], 'minimum_macos': minimum, 'binaries': binaries, 'unsigned_sha256': originals, 'files': files,
                    'test_model_included': args.test_model is not None, 'license_scope': 'fixed backend source license inventory; complete Rust dependency/license release review remains pending'}
        (stage / 'manifest.json').write_text(json.dumps(manifest, indent=2) + '\n')
        verify_bundle(stage)
        if STAGED.exists():
            # Only a previously valid owned staging bundle is replaced. Unknown
            # directories or user edits require explicit diagnosis, not deletion.
            verify_bundle(STAGED, require_current=False)
            backup = STAGED.with_name('model-bundle-previous')
            if backup.exists():
                verify_bundle(backup, require_current=False); shutil.rmtree(backup)
            os.replace(STAGED, backup)
        os.replace(stage, STAGED)
    # Native Assets watches this regular input even before the first bundle exists.
    # Publishing never deletes a concurrent compiler's generated output directory.
    from model_bundle import hook_input
    hook_input(STAGED.parent,digest(STAGED / 'manifest.json'))
    print(json.dumps({'bundle': str(STAGED), 'manifest_sha256': digest(STAGED / 'manifest.json'), 'minimum_macos': minimum,
                      'test_model_included': args.test_model is not None, 'certification': 'ad-hoc development artifact integrity only; no production signing, packaged execution or lower-OS runtime certificate'}, indent=2))


if __name__ == '__main__':
    STAGED.parent.mkdir(parents=True, exist_ok=True)
    descriptor = os.open(STAGED.parent / 'model-bundle.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, 'a') as guard:
        if os.fstat(guard.fileno()).st_nlink != 1:
            raise RuntimeError('Linked bundle preparation lock')
        fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
        main()
