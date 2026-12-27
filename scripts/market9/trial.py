"""Relay only the two known, test-only fixture events to the local pilot operator."""
import json
from pathlib import Path
import sys
import time
import uuid

root = Path(__file__).resolve().parent
assert __debug__ and sys.argv[1:3] == ['--database-url-file', 'scratch-only']
args = sys.argv[3:]
if args == ['start', '--sandbox-funds']:
    ids = []
else:
    assert args[0:2] == ['list-node', '--provider'] and args[3] == '--node' and args[5] == '--price-version'
    assert args[7:] == ['--max-jobs','1','--max-credits','1000','--hours','1']
    ids = [args[2], args[4], args[6]]
    assert all(str(uuid.UUID(x, version=4)) == x for x in ids)
name = args[0]
inbox = root/(name+'.request')
reply = root/(name+'.result')
assert not inbox.exists() and not reply.exists()
staging = root/(name+'.part')
staging.write_text(json.dumps(ids))
staging.rename(inbox)
for _ in range(300):
    if reply.exists():
        print(json.dumps(json.loads(reply.read_text())))
        break
    time.sleep(.1)
else:
    raise TimeoutError('Local trial operator unavailable')
