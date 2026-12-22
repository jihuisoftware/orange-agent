#!/usr/bin/env python3.12
"""Foreground local scheduler. Each poll opens a fresh fenced host and releases its journal before waiting."""
import argparse
import json
from pathlib import Path
import signal
import subprocess
import sys
import time

def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--cli",required=True,type=Path);cli.add_argument("--config",required=True,type=Path)
    cli.add_argument("--schedule",required=True);cli.add_argument("--grant",required=True);cli.add_argument("--activation",required=True)
    cli.add_argument("--interval-seconds",default=15,type=int);cli.add_argument("--until-one-run",action="store_true")
    cli.add_argument("--deadline-seconds",type=int,help="Stop this local watcher after the requested observation period")
    args=cli.parse_args()
    if not 1<=args.interval_seconds<=60:cli.error("interval must be 1..60 seconds")
    if args.deadline_seconds is not None and args.deadline_seconds<1:cli.error("deadline must be positive")
    cmd=[args.cli.resolve(strict=True),args.config.resolve(strict=True),"schedule-tick",args.schedule,args.grant,args.activation]
    end=None if args.deadline_seconds is None else time.monotonic()+args.deadline_seconds
    while end is None or time.monotonic()<end:
        with subprocess.Popen(cmd,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True) as child:
            try:
                out,error=child.communicate(timeout=None if end is None else max(.01,end-time.monotonic()))
            except (KeyboardInterrupt,subprocess.TimeoutExpired):
                if child.poll() is None:child.send_signal(signal.SIGINT)
                try:child.communicate(timeout=8)
                except subprocess.TimeoutExpired:child.kill();child.wait()
                raise
        if child.returncode:
            if error.strip() not in ("Error: Busy","Error: Journal(Busy)"):
                sys.stderr.write(error);return child.returncode
        else:
            report=json.loads(out)
            tick=report["tick"];phase=report["phase"]
            if tick["reconciliation_required"]:
                print(json.dumps(report),flush=True);return 75
            if tick["occurrence"] or phase is not None:print(json.dumps(report),flush=True)
            if phase in ("failed","limited","cancelled","recovery_required"):return 1
            if args.until_one_run and phase=="completed":return 0
        delay=args.interval_seconds if end is None else min(args.interval_seconds,max(0,end-time.monotonic()))
        time.sleep(delay)
    return 124

if __name__=="__main__":
    try:raise SystemExit(main())
    except subprocess.TimeoutExpired:raise SystemExit(124)
    except KeyboardInterrupt:raise SystemExit(130)
