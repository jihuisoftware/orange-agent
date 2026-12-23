"""Explicit generated module/DTO/command allowlist; no implicit Host exports."""
import hashlib
import json
import re

def verify_surface(root, app, contract):
    modules={'host':{'classes':contract['public_classes'],'functions':contract['public_functions']},**contract.get('additional_public_modules',{})}
    generated=app/'lib/src/rust'
    allowed={'frb_generated.dart','frb_generated.io.dart','frb_generated.web.dart'}|{'api/'+name+'.dart' for name in modules}
    actual={p.relative_to(generated).as_posix() for p in generated.rglob('*.dart')}
    if actual!=allowed:raise SystemExit('Unreviewed generated module inventory: '+str(sorted(actual^allowed)))
    for name,expected in modules.items():
        source=(generated/'api'/(name+'.dart')).read_text()
        classes=sorted(re.findall(r'^(?:abstract )?class (\w+)',source,re.M))
        functions=sorted(re.findall(r'^Future<[^\n]+> (\w+)\(',source,re.M))
        if classes!=sorted(expected['classes']) or functions!=sorted(expected['functions']):
            raise SystemExit('Unreviewed FRB surface in '+name+': '+str({'classes':classes,'functions':functions}))
    expected_sources={'mod.rs'}|{name+'.rs' for name in modules}
    actual_sources={p.relative_to(root/'crates/desktop-bridge/src/api').as_posix() for p in (root/'crates/desktop-bridge/src/api').rglob('*.rs')}
    if actual_sources!=expected_sources:raise SystemExit('Unreviewed Rust API module inventory')


def bridge_manifest(root, app, contract):
    rust_file=root/'crates/desktop-bridge/src/frb_generated.rs';dart_file=app/'lib/src/rust/frb_generated.dart'
    rust_hash=re.search(r'FLUTTER_RUST_BRIDGE_CODEGEN_CONTENT_HASH: i32 = (-?\d+)',rust_file.read_text()).group(1)
    dart_hash=re.search(r'rustContentHash => (-?\d+)',dart_file.read_text()).group(1)
    if rust_hash!=dart_hash:raise SystemExit('Rust/Dart codegen hash mismatch')
    files=[rust_file,*sorted((app/'lib/src/rust').rglob('*.dart'))]
    inputs=[root/'crates/desktop-bridge/build.rs',root/'scripts/shared_inputs.py',root/'config/orange-network.lock.json',root/'config/runtime.lock.json',root/'config/bridge-tools.lock.json',root/'crates/desktop-bridge/Cargo.toml',root/'crates/desktop-bridge/rust-toolchain.toml',root/'crates/desktop-bridge/src/lib.rs',root/'crates/desktop-bridge/src/host.rs',root/'crates/desktop-bridge/src/actor.rs',root/'crates/desktop-bridge/src/host/runs.rs',root/'crates/desktop-bridge/src/api/mod.rs',root/'crates/desktop-bridge/src/api/host.rs',app/'flutter_rust_bridge.yaml',app/'pubspec.lock']
    inputs.append(root/'config/vision-model.lock.json')
    inputs.extend(sorted((root/'crates/desktop-bridge/src/api').rglob('*.rs')))
    inputs.extend([root/'config/personal-account-origin.json',root/'scripts/bridge_surface.py',root/'scripts/generate-bridge.py'])
    inputs.extend(sorted((root/'crates/desktop-bridge/src/service').rglob('*.rs')))
    inputs.extend(sorted((root/'crates/desktop-bridge/src/host').rglob('*.rs')))
    inputs.extend(sorted((root/'crates/desktop-bridge/src/actor').rglob('*.rs')))
    manifest={'codegen_version':contract['flutter_rust_bridge'],'content_hash':rust_hash,'source_sha256':{str(p.relative_to(root)):hashlib.sha256(p.read_bytes()).hexdigest() for p in inputs},'generated_sha256':{str(p.relative_to(root)):hashlib.sha256(p.read_bytes()).hexdigest() for p in files}}
    return manifest

def verify_locked_bridge(root, app):
    contract=json.loads((root/'config/bridge-tools.lock.json').read_bytes())
    verify_surface(root,app,contract)
    actual=bridge_manifest(root,app,contract)
    locked=json.loads((root/'config/generated-bridge.lock.json').read_bytes())
    for group in ('source_sha256','generated_sha256'):
        for name in sorted(actual[group].keys()|locked.get(group,{}).keys()):
            if actual[group].get(name)!=locked.get(group,{}).get(name):
                raise SystemExit('Stale bridge generation: '+name)
    if actual!=locked:
        raise SystemExit('Stale bridge generator version or paired content hash')


def verify_codec_change(previous,current):
    """FRB may leave its hash unchanged after a returned DTO gains fields."""
    if previous['content_hash']!=current['content_hash']:
        return
    def modules(lock):
        return {name:digest for name,digest in lock['generated_sha256'].items()
                if '/lib/src/rust/api/' in name and name.endswith('.dart')}
    if modules(previous)!=modules(current):
        raise SystemExit('Generated API changed without an ABI hash change. Version the affected Rust entry point before regenerating.')
