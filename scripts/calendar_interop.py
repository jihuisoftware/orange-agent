"""Check the actual released calendar CLI in an empty working directory, without a journal or model."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

def local_calendar(binary,vectors):
    binary=Path(binary).resolve(strict=True)
    schedule="00000000-0000-4000-8000-000000000001";owner="owner-a"
    with tempfile.TemporaryDirectory(prefix="calendar-without-state-") as scratch:
        def run(mode,body,zone="UTC",invalid=False):
            request=body if isinstance(body,bytes) else json.dumps(body).encode()
            child=subprocess.run([binary,mode],input=request,env={"PATH":os.defpath,"TZ":zone},cwd=scratch,capture_output=True,timeout=8)
            if invalid:
                assert child.returncode and not child.stdout;return None
            child.check_returncode();return json.loads(child.stdout)
        previews=[]
        for case in vectors["cases"]:
            q=case["preview"];a=run("calendar-preview",q);b=run("calendar-preview",q,"Pacific/Honolulu")
            assert a==b and a["tzdb_version"]==vectors["tzdb_version"] and a["time_zone"]==case["expected_zone"]
            assert a["upcoming"][0]==case["first"] and (a["catch_up"] or {}).get("scheduled_utc")==case["catch_up_utc"],case["name"]
            previews.append(a)
            if "processed_through_utc" in q:continue
            coords=dict(owner_id=owner,schedule_id=schedule,as_of_utc=q["as_of_utc"],rule=q["rule"],limit=q["limit"])
            saved=run("calendar-forecast",coords)
            assert (saved["owner_id"],saved["schedule_id"],saved["as_of_utc"])==(owner,schedule,q["as_of_utc"])
            for row,slot in zip(saved["upcoming"],a["upcoming"],strict=True):
                digest=hashlib.sha256(b"orange-request-v1\0schedule.calendar-occurrence.v1\0"+json.dumps([owner,schedule,slot["scheduled_utc"]],separators=(",",":")).encode()).hexdigest()
                assert row=={"occurrence_id":digest,"slot":slot}
        q=vectors["cases"][0]["preview"]
        for bad in [{**q,"limit":17},{**q,"execute":True},{**q,"as_of_utc":"not-an-instant"},b" "*16385]:
            run("calendar-preview",bad,invalid=True)
        assert not list(Path(scratch).iterdir()),"Pure preview created local state"
        return previews
