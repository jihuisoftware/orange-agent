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
    'producer': '3e0444ff87745758a0a44982e2632b5650c57849',
    'source': 'contracts/personal-node/v1.rs',
    'snapshot': WIRE,
    'sha256': '5381feca75a004a051e26627ca0d70634134a965c5712561b26146fc049a4c41',
}
if (lock != expected or source.resolve() != source or
        hashlib.sha256(source.read_bytes()).hexdigest() != expected['sha256']):
    raise ValueError('Unreviewed personal device protocol')
print('PASS pinned personal-device request, CPU/GPU backend and approval contract',lock['producer'])

schedule = json.loads((ROOT/'config/owned-run.lock.json').read_bytes())
expected = {
    'producer': 'dce7b13c4faf0f4e1c4b278afa12007e7bb4f3bb',
    'source': 'contracts/personal-node/run_v2.rs',
    'snapshot': 'crates/desktop-bridge/src/host/owned_node/run_wire.rs',
    'sha256': 'a65dd18ce825e38d10ec2f03425b62f931677143334710b3b9c2c51cd74dfbe1',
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
expected={'producer': '3e0444ff87745758a0a44982e2632b5650c57849', 'source': 'contracts/personal-node/pool_v4.rs', 'snapshot': 'crates/desktop-bridge/src/host/owned_node/pool_wire.rs', 'sha256': '137a3dff1f826f817784c420568e8e70cc49b999340c62ed185ccc72450bb608'}
wire=ROOT/expected['snapshot']
if pool!=expected or wire.resolve()!=wire or hashlib.sha256(wire.read_bytes()).hexdigest()!=expected['sha256']:
    raise ValueError('Unreviewed private pool protocol')
print('PASS pinned personal pool admission and ticket contract', pool['producer'])
