"""Supply statement browser handoff and live revocation in a private integration test."""
import json
from pathlib import Path
import re
import subprocess
import tempfile
import time
from urllib.parse import urlsplit,parse_qs
import uuid

from environment import APP,tool_environment


def qualify(sql,login,tls,bridge,user,owner,page):
    env,tools=tool_environment()
    env.update(CARGO_NET_OFFLINE="true",CARGO_BUILD_JOBS="1",CARGO_INCREMENTAL="0",CARGO_PROFILE_DEV_DEBUG="0",
               ORANGE_STATEMENT_BRIDGE=str(bridge.resolve(strict=True)))
    with tempfile.TemporaryDirectory(prefix="oa-statement-") as folder,tempfile.TemporaryFile() as log:
        tmp=Path(folder).resolve()
        (tmp/"host").mkdir(mode=0o700)
        (tmp/"ca.pem").write_bytes((tls/"ca.pem").read_bytes())
        env["ORANGE_STATEMENT_WORK"]=str(tmp)
        child=subprocess.Popen([tools["flutter"],"--suppress-analytics","test","--no-pub","--reporter",
                 "expanded","acceptance/supply_statement_test.dart"],cwd=APP,env=env,stdout=log,stderr=subprocess.STDOUT)
        grant=proof=None
        withdrawn=False
        try:
            end=time.monotonic()+235
            while child.poll() is None:
                if (tmp/"url").is_file():
                    assert not grant
                    address=urlsplit((tmp/"url").read_text())
                    (tmp/"url").unlink()
                    assert address.scheme=="https" and address.netloc=="127.0.0.1:43122"
                    assert address.path=="/api/v1/auth/desktop-supply-statement" and not address.fragment
                    fields=parse_qs(address.query,strict_parsing=True)
                    assert set(fields)=={"grant","verifier"} and all(len(values)==1 for values in fields.values())
                    assert re.fullmatch("[a-f0-9]{64}",fields["verifier"][0])
                    grant=str(uuid.UUID(fields["grant"][0]))
                    proof=login(address.path+"?"+address.query)
                    assert sql(f"SELECT user_id,owner_id,desktop_scope FROM personal_job_pairings "
                               f"WHERE pairing_id='{grant}' AND NOT accepted")==f"{user}|{owner}|supply:statement"
                    target=tmp/"new"
                    target.touch(mode=0o600)
                    target.write_text(json.dumps(dict(proof=proof,grant=grant,pending=page["pending"],
                                      references=[row["reference"] for row in page["data"]])))
                    target.replace(tmp/"confirmation")
                if (tmp/"withdraw").is_file():
                    assert grant and proof and not withdrawn
                    (tmp/"withdraw").unlink()
                    assert sql(f"SELECT count(*) FROM personal_job_grants WHERE grant_id='{grant}' AND NOT revoked")=="1"
                    sql(f"UPDATE user_sessions SET revoked=true WHERE session_id IN "
                        f"(SELECT session_id FROM personal_job_grants WHERE grant_id='{grant}')")
                    assert sql(f"SELECT count(*) FROM personal_job_grants WHERE grant_id='{grant}' AND revoked")=="1"
                    withdrawn=True
                    (tmp/"revoked").touch()
                if time.monotonic()>end:raise TimeoutError("Statement UI driver timed out")
                time.sleep(.06)
            log.seek(0)
            text=log.read().decode(errors="replace")
            if proof:text=text.replace(proof,"[redacted]")
            print(re.sub(r"o[a-z]1\.[a-f0-9.-]+","[redacted]",text),flush=True)
            assert child.returncode==0 and "+1: All tests passed!" in text and withdrawn
            for file in (tmp/"host").rglob("*.sqlite*"):
                data=file.read_bytes()
                assert b"oh1." not in data and proof.encode() not in data
                assert all(row["reference"].encode() not in data for row in page["data"])
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=20)
    print("PASS Flutter independent statement consent, exact balances, failed and cancelled filters, live revocation and no persisted statement entries",flush=True)
