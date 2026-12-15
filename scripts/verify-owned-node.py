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
