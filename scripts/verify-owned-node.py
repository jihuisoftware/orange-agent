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
