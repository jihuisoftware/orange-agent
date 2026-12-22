#!/usr/bin/env python3
"""Install the per-user macOS schedule for this checkout, or print its label."""
import hashlib
import os
from pathlib import Path
import plistlib
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
label = "dev.orangeagent.cache." + hashlib.sha256(os.fsencode(root)).hexdigest()[:12]
if sys.argv[1:] == ["--label"]:
    print(label)
    sys.exit(0)
if sys.argv[1:] or sys.platform != "darwin":
    sys.exit("Run without arguments on macOS, or use --label.")
domain = "gui/" + str(os.getuid())
agents = Path.home() / "Library/LaunchAgents"
logs = root / "services_plan/execution/maintenance"
logs.mkdir(parents=True, exist_ok=True)
agents.mkdir(parents=True, exist_ok=True)
plist = agents / (label + ".plist")
spec = dict(Label=label, ProgramArguments=["/usr/bin/python3","-B",str(root/"scripts/workspace-maintenance.py"),"--apply"],
            StartCalendarInterval={"Hour":3,"Minute":30}, ProcessType="Background", Nice=10,
            StandardOutPath="/dev/null", StandardErrorPath=str(logs/"launchd-error.log"))
if plist.exists():
    if plist.is_symlink() or plistlib.loads(plist.read_bytes()) != spec:
        sys.exit("Existing LaunchAgent differs: " + str(plist))
else:
    with plist.open("xb") as f:
        plistlib.dump(spec, f)
job = domain + "/" + label
if subprocess.run(["/bin/launchctl","print",job],capture_output=True).returncode:
    subprocess.run(["/bin/launchctl","bootstrap",domain,plist],check=True)
subprocess.run(["/bin/launchctl","print",job],check=True,stdout=subprocess.DEVNULL)
print(job)
