#!/usr/bin/env python3.12
"""Isolated workbench to mission flow with the pinned local 0.5B profile."""
import argparse
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

from environment import APP, ROOT, tool_environment


def exercise(root, args):
    env,tools=tool_environment()
    env.update(ORANGE_COLLABORATION_ROOT=str(root),ORANGE_COLLABORATION_BRIDGE=str(args.bridge.resolve(strict=True)))
    subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                    '--reporter','expanded','acceptance/workbench_mission_test.dart'],
                   cwd=APP,env=env,check=True,timeout=420)


if __name__=='__main__':
    if not __debug__:raise SystemExit('Assertions required')
    os.umask(0o077)
    parser=argparse.ArgumentParser()
    parser.add_argument('--runtime',type=Path,required=True)
    parser.add_argument('--model-host',type=Path,default=ROOT/'target/debug/orange-model-host')
    parser.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    args=parser.parse_args()
    args.references=args.gateway=False
    fixture=runpy.run_path(str(ROOT/'scripts/check-chat.py'))
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-mission-hub-') as tmp:
        fixture['local'](Path(tmp),args,run_case=exercise)
    print('PASS local 0.5B mission workbench, host stopped')
