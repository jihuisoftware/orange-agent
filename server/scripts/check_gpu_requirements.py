"""Local operator entry-point verification; an actual reviewed hardware trial is recorded separately."""
import json
from pathlib import Path
import subprocess
import tempfile

def check_local_admission(exe):
    ids=["GPU-79000000-bbaa-4000-8000-000000000001","GPU-79000000-bbaa-4000-8000-000000000002"]
    req=dict(version=1,model_sha256="a"*64,execution_digest="b"*64,topology_sha256="c"*64,ranks=[dict(rank=i,uuid=value,required_mib="1") for i,value in enumerate(ids)])
    with tempfile.TemporaryDirectory(prefix="broker-operator-boundary-") as raw:
        root=Path(raw);call=lambda data:subprocess.run([exe,"verify-gpu-group",root],input=json.dumps(data),capture_output=True,text=True,timeout=40)
        rejected=call({**req,"launch_backend":True});assert rejected.returncode and not rejected.stdout and not list(root.iterdir())
        actual=call(req);assert actual.returncode==2
        result=json.loads(actual.stdout)
        assert not result["broker_exercised"] and result["models_launched"]==0 and not list(root.iterdir())
        return dict(installed_cli=True,actual_driver=result["assessment"]["probe_status"],actual_decision=result["assessment"]["decision"],
                    unreviewed_profile_allocations=0,models_launched=0,unknown_command_fields_refused=True,hardware_group_certified=False)
