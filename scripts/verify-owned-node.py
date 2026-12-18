#!/usr/bin/env python3
"""Check the self-contained, reviewed node contract during normal offline builds."""
from pathlib import Path
import hashlib
import json

ROOT = Path(__file__).resolve().parents[1]
WIRE = 'crates/desktop-bridge/src/host/owned_node/wire.rs'
lock = json.loads((ROOT/'config/owned-node.lock.json').read_bytes())
source = ROOT/WIRE
expected = {
    'producer': '4a8943f5930c3fbb45909434b782bad19bb23f54',
    'source': 'contracts/personal-node/v1.rs',
    'snapshot': WIRE,
    'sha256': '6dff173191aca43334f393c44c188d96ec9b9bde0d8379bd104c0b806a2e4f6b',
}
if (lock != expected or source.resolve() != source or
        hashlib.sha256(source.read_bytes()).hexdigest() != expected['sha256']):
    raise ValueError('Unreviewed personal device protocol')
print('PASS pinned personal-device request, CPU/GPU backend and approval contract',lock['producer'])

schedule = json.loads((ROOT/'config/owned-run.lock.json').read_bytes())
expected = {
    'producer': '4a8943f5930c3fbb45909434b782bad19bb23f54',
    'source': 'contracts/personal-node/run_v2.rs',
    'snapshot': 'crates/desktop-bridge/src/host/owned_node/run_wire.rs',
    'sha256': 'ae3b7d7f4a00f75bcd34e741f23b35e1198221771b97f0c6610236cea6b4edaa',
}
source = ROOT/expected['snapshot']
if (schedule != expected or source.resolve() != source or
        hashlib.sha256(source.read_bytes()).hexdigest() != expected['sha256']):
    raise ValueError('Unreviewed scheduled private text protocol')
print('PASS pinned scheduled text contract', schedule['producer'])

if hashlib.sha256((ROOT/'config/cargo-offline.json').read_bytes()).hexdigest()!='181dbfee0d5de4a28a7035d314b5ab16aafa82f3156a7e6dd048e5190087bd99':
    raise ValueError('Unreviewed frozen dependency set')
workspace = json.loads((ROOT/'config/owned-workspace.lock.json').read_bytes())
if workspace['producer']!='63b360b75401f1487f49798d1130e0274301c45f':
    raise ValueError('Unknown workspace contract revision')
if (workspace['cargo_vm_sha256']!='bbf92a2eca027b5a06220515484d9a1b0572879dafbb9b7ab5f81b0d40dc1f74' or
        workspace['cargo_layout_sha256']!='83df3d25d2f64155cdbc394d58a6599d64aab1e4f29241892b6b1f137ce4394d' or
        hashlib.sha256((ROOT/'crates/desktop-bridge/src/host/cargo_layout.rs').read_bytes()).hexdigest()!=workspace['cargo_layout_sha256'] or
        workspace['cargo_vm_sha256'] not in (ROOT/workspace['snapshot']).read_text()):
    raise ValueError('Unreviewed Cargo workspace profile or manifest rules')
if (workspace['rust_vm_sha256']!='489351039a52cb764b2735d63c00de8f708eb011f638500f51c30fba319770c3' or
        workspace['producer_archive_sha256']!='ffbeec8754b65cb9d51d1b64870ee0c3460bb7960c35e948462114b4794875b8' or
        workspace['source']!='contracts/personal-node/workspace_v3.rs' or
        workspace['rust_vm_sha256'] not in (ROOT/'crates/desktop-bridge/src/host/owned_node/project/rust_test.rs').read_text()):
    raise ValueError('Unreviewed personal KVM profile')
for key,name,pin in [('snapshot','workspace_wire.rs','a1e89b4ae94df49caa6c9c20e0d77105fb78daa96f09c01a6faef6dfb788524f'),
                     ('module','summary.wasm','4799be8ecea8ba69611d341ac6caeb2c5099a57f4ca568e3ed828c42ac09665a')]:
    file = ROOT/workspace[key]
    if (file!=ROOT/'crates/desktop-bridge/src/host/owned_node'/name or file.resolve()!=file or
            hashlib.sha256(file.read_bytes()).hexdigest()!=pin or
            workspace['module_sha256' if key=='module' else 'sha256']!=pin):
        raise ValueError('Unreviewed workspace module or protocol')
print('PASS pinned virtual workspace protocol and summary module',workspace['producer'])

pool=json.loads((ROOT/'config/owned-pool.lock.json').read_bytes())
expected={'producer': 'ded7623ef21a47bc44fc777d112c4d587ec80e2a', 'source': 'contracts/personal-node/pool_v4.rs', 'snapshot': 'crates/desktop-bridge/src/host/owned_node/pool_wire.rs', 'sha256': 'a4a27f603beadc84ca4e1bb868ca34540d75ff0e59b1aab240c488e23994c946'}
wire=ROOT/expected['snapshot']
if pool!=expected or wire.resolve()!=wire or hashlib.sha256(wire.read_bytes()).hexdigest()!=expected['sha256']:
    raise ValueError('Unreviewed private pool protocol')
print('PASS pinned personal pool admission and ticket contract', pool['producer'])
