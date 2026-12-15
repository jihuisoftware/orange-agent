"""Pair two separate local Keycloak users via the actual private HTTPS grant endpoints."""
from pathlib import Path
import json
import os
import re
import subprocess
import tempfile
import time
import uuid
from urllib.parse import urlencode

from environment import APP,tool_environment


def review(sql,login,tls,bridge,parties):
    if not __debug__ or set(parties)!={'supplier','requester'}:
        raise ValueError("Two reviewed test identities required")
    assert parties['supplier']!=parties['requester']
    env,tools=tool_environment()
    def balances():
        return sql("""SELECT (SELECT count(*) FROM ledger_transactions),
                          (SELECT count(*) FROM ledger_entries),
                          (SELECT jsonb_agg(to_jsonb(w) ORDER BY owner_id) FROM wallets w)""")
    before=balances()
    with tempfile.TemporaryDirectory(prefix='oa-two-users-',dir='/private/tmp') as tmp,tempfile.TemporaryFile() as log:
        root=Path(tmp)
        (root/'host').mkdir(mode=0o700)
        (root/'tls').mkdir(mode=0o700)
        (root/'tls/ca.pem').write_bytes((tls/'ca.pem').read_bytes())
        env.update(ORANGE_DIALOGUE_DIR=str(root),ORANGE_DIALOGUE_LIB=str(bridge.resolve(strict=True)),CARGO_NET_OFFLINE='true')
        child=subprocess.Popen([tools['flutter'],'--suppress-analytics','--no-version-check','test','--no-pub',
                               '--reporter','expanded','acceptance/delivery_dialogue_test.dart'],cwd=APP,env=env,
                               stdout=log,stderr=subprocess.STDOUT)
        waiting=['supplier','requester']
        proofs=[]
        try:
            end=time.monotonic()+220
            while child.poll() is None:
                if time.monotonic()>=end:
                    raise TimeoutError('Personal dialogue activation deadline')
                if waiting:
                    role=waiting[0]
                    path=root/(role+'.json')
                    if path.exists():
                        fields=json.loads(path.read_bytes())
                        assert set(fields)=={'grant','verifier'}
                        grant=str(uuid.UUID(fields['grant']))
                        assert re.fullmatch('[a-f0-9]{64}',fields['verifier'])
                        proof=login('/api/v1/auth/desktop-delivery-review?'+urlencode(fields),role)
                        proofs.append(proof)
                        user,owner=parties[role]
                        assert sql(f"SELECT user_id,owner_id,desktop_scope FROM personal_job_pairings WHERE pairing_id='{grant}' AND NOT accepted")==f'{user}|{owner}|delivery:review'
                        tmp_file=root/'pending'
                        tmp_file.touch(mode=0o600)
                        tmp_file.write_text(proof)
                        tmp_file.replace(root/(role+'.proof'))
                        waiting.pop(0)
                time.sleep(.08)
            log.seek(0)
            output=log.read().decode(errors='replace')
            for secret in proofs:
                output=output.replace(secret,'[redacted]')
            print(re.sub(r'o[a-z]1\.[a-f0-9.-]+','[redacted]',output),flush=True)
            assert child.returncode==0 and not waiting and 'All tests passed!' in output
            assert 'role=supplier receipt=answered' in output and 'role=requester receipt=resolved' in output
            assert sql("SELECT count(*) FROM personal_job_grants WHERE desktop_scope='delivery:review' AND revoked")=='2'
            assert sql("SELECT count(*) FROM personal_job_grants WHERE NOT revoked")=='0'
            assert sql("SELECT count(*) FROM personal_review_closures WHERE action='resolved'")=='1'
            assert sql("SELECT count(DISTINCT author) FROM personal_review_positions")=='2'
            assert balances()==before
            for db in (root/'host').rglob('*.sqlite*'):
                raw=db.read_bytes()
                assert b'od1.' not in raw and all(x.encode() not in raw for x in proofs)
        finally:
            if child.poll() is None:
                child.terminate()
                try:child.wait(15)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
                    raise
