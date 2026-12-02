#!/usr/bin/env python3.12
"""Validate the released launcher's systemd user unit syntax with the guest's actual systemd parser."""
import argparse
import json
from pathlib import Path
import subprocess

ROOT=Path(__file__).resolve().parents[1]
GUEST="""
import json,sys,tempfile
from pathlib import Path
import subprocess
src=json.load(sys.stdin)
with tempfile.TemporaryDirectory() as temp:
    root=Path(temp)/'example $role %n'
    root.mkdir()
    tool=root/'platform-role.py';tool.write_text(src['tool'])
    file=root/'roles.json';file.write_text(json.dumps(src['roles']))
    units=[]
    for role in ('user-api','admin-api','cloud-host-gateway','worker-gateway','cloud-host-node','worker'):
        result=subprocess.check_output([sys.executable,'-I',str(tool),'systemd',str(file),role],text=True)
        assert 'example $$role %%n' in result and 'DATABASE_URL=' not in result and 'KillSignal=SIGINT' in result
        unit=root/('orange-'+role+'.service');unit.write_text(result);units.append(str(unit))
    subprocess.run(['systemd-analyze','verify',*units],check=True,timeout=45)
    print(json.dumps({'validated_role_units':len(units),'systemd':subprocess.check_output(['systemd-analyze','--version'],text=True).splitlines()[0],
                      'system_service_installed':False}))
"""


if __name__=="__main__":
    cli=argparse.ArgumentParser()
    cli.add_argument("--package-root",type=Path)
    args=cli.parse_args()
    package=args.package_root or ROOT/"distribution/platform"
    spec=json.loads((package/"config/development-roles.example.json").read_bytes())
    spec["roles"]["worker-gateway"].update(placement="standalone",database_url_file="private/worker-database-url")
    for role in ("cloud-host-node","worker"):spec["roles"][role]={"config_file":"private/"+role+".json"}
    payload=json.dumps({"roles":spec,"tool":(package/"platform-role.py").read_text()})
    subprocess.run(["colima","ssh","--profile","orange-agent","--","python3","-c",GUEST],input=payload,text=True,check=True,timeout=70)
