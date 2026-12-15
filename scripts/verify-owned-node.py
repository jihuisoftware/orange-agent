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
    'producer': 'bcaeb99c4214fd2db9eb4e1045a701512226b71e',
    'source': 'contracts/personal-node/v1.rs',
    'snapshot': WIRE,
    'sha256': '14c83015502cb07ab8863e80af313cd0f75586588eb19aae0c84665603aea2f8',
}
if (lock != expected or source.resolve() != source or
        hashlib.sha256(source.read_bytes()).hexdigest() != expected['sha256']):
    raise ValueError('Unreviewed personal device protocol')
print('PASS pinned personal-device request, CPU/GPU backend and approval contract',lock['producer'])

schedule = json.loads((ROOT/'config/owned-run.lock.json').read_bytes())
expected = {
    'producer': '625dbbece797db354edfa14ce533d0e4b23dcd82',
    'source': 'contracts/personal-node/run_v2.rs',
    'snapshot': 'crates/desktop-bridge/src/host/owned_node/run_wire.rs',
    'sha256': 'a8ff073cc55c08c2c2aae6cdae754e84e36467de7606934a2c8b98a52ae47285',
}
source = ROOT/expected['snapshot']
if (schedule != expected or source.resolve() != source or
        hashlib.sha256(source.read_bytes()).hexdigest() != expected['sha256']):
    raise ValueError('Unreviewed scheduled private text protocol')
print('PASS pinned scheduled text contract', schedule['producer'])

workspace = json.loads((ROOT/'config/owned-workspace.lock.json').read_bytes())
if workspace['producer']!='1bbb82feed1d07d49fbe332d98bfb31869a7a41b':
    raise ValueError('Unknown workspace contract revision')
if (workspace['cargo_vm_sha256']!='b882260b92649937b2b11797f074e7517bb313fc636a2a5bcd4ebeaf0965a417' or
        workspace['cargo_layout_sha256']!='31fab1fd546cb0d62acc1e745da7c7ce17c350b3467515c8d087c373ad34cc2e' or
        hashlib.sha256((ROOT/'crates/desktop-bridge/src/host/cargo_layout.rs').read_bytes()).hexdigest()!=workspace['cargo_layout_sha256'] or
        workspace['cargo_vm_sha256'] not in (ROOT/workspace['snapshot']).read_text()):
    raise ValueError('Unreviewed Cargo workspace profile or manifest rules')
if (workspace['rust_vm_sha256']!='489351039a52cb764b2735d63c00de8f708eb011f638500f51c30fba319770c3' or
        workspace['producer_archive_sha256']!='0b1c903fcb69efe3a565ce62391dd006a4f48403cf395937f5ad018b85ec4d04' or
        workspace['source']!='contracts/personal-node/workspace_v3.rs' or
        workspace['rust_vm_sha256'] not in (ROOT/'crates/desktop-bridge/src/host/owned_node/project/rust_test.rs').read_text()):
    raise ValueError('Unreviewed personal KVM profile')
for key,name,pin in [('snapshot','workspace_wire.rs','207fde4eb99518ee435a6fc9edc5313def3e6e8f55221495f966afffb8826827'),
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
