"""Admit local CPU test loads one at a time for callers sharing an immutable GGUF."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import platform
import re
import subprocess


def available_memory():
    if platform.system()=="Linux":
        try:raw=Path("/proc/meminfo").read_text()
        except OSError:return None
        match=re.search(r"^MemAvailable:\s*(\d+) kB$",raw,re.M)
        if match:return int(match[1])*1024,"linux_mem_available"
    if platform.system()=="Darwin":
        try:raw=subprocess.check_output(["/usr/bin/vm_stat"],text=True,timeout=3)
        except (OSError,subprocess.SubprocessError):return None
        size=re.search(r"page size of (\d+) bytes",raw)
        free=re.search(r"^Pages free:\s*(\d+)\.$",raw,re.M)
        inactive=re.search(r"^Pages inactive:\s*(\d+)\.$",raw,re.M)
        if size and free and inactive and int(size[1])>0:
            return (int(free[1])+int(inactive[1]))*int(size[1]),"darwin_free_and_inactive_pages"
    return None


def check_budget(model):
    budgets=[]
    override=os.environ.get("ORANGE_TEST_MODEL_RAM_LIMIT_BYTES")
    if override is not None:
        if not re.fullmatch(r"0|[1-9][0-9]{0,18}",override):raise ValueError("Invalid local test RAM budget")
        budgets.append((int(override),"configured_test_limit"))
    measured=available_memory()
    if measured is not None:budgets.append(measured)
    if budgets:
        available,source=min(budgets)
        if available<model["bytes"]:
            report={"disposition":"skip_insufficient_model_memory","budget_source":source,"available_bytes":available,
                    "weight_bytes":model["bytes"],"model_sha256":model["sha256"],"model_launched":False}
            print(json.dumps(report),flush=True)
            raise SystemExit(77)


@contextmanager
def weight_slot(path,model):
    # Read-only weight files remain immutable. This advisory lock coordinates only local test processes.
    with path.open("rb") as weight:
        fcntl.flock(weight,fcntl.LOCK_EX)
        check_budget(model)
        yield
