#!/usr/bin/env python3.12
"""Isolated 9B goal, guided steps, daemon recovery or revision and reading. No replay."""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import runpy
import shlex
import subprocess as sp
import tempfile
from urllib.parse import urlsplit

from environment import APP, ROOT, tool_environment

# This is the reviewed 9B-only Ubuntu test node, not the installed LAN service.
NODE = '8b0f73b61e5260db80b075a5037c2646d77c88b3906fbe88cf0c6d7b7888837f'


def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()


def run(args):
    if not __debug__:
        raise ValueError('Verification requires assertions')
    os.umask(0o077)
    repo = ROOT.parents[1]
    node = repo / 'server/.local/g7-personal/node9/orange-personal-node'
    bridge = args.bridge.resolve(strict=True)
    daemon = args.daemon.resolve(strict=True) if args.daemon else None
    workflow = args.revision_reading
    guided = args.guided
    filename = 'revision_reading.dart' if workflow else ('daemon_recovery.dart' if daemon else 'device_goal_plan.dart')
    if guided:
        filename = 'guided_device.dart'
    driver = APP / 'acceptance' / filename
    prefix = 'WORKFLOW ' if workflow else ('DAEMON ' if daemon else 'GOAL ')
    count = 6 if workflow else 1
    if guided:
        prefix, count = 'GUIDED ', 3
    ssh_tool = repo / 'server/.local/ubuntu-ssh'
    assert digest(node) == NODE and bridge.is_file()
    trial = runpy.run_path(str(ROOT/'scripts/check-ubuntu-queue.py'))
    lab = runpy.run_path(str(ROOT/'scripts/check-ubuntu-relay.py'))
    env, tools = tool_environment()
    log = args.receipt.resolve()
    claim = log.with_suffix('.claim')
    if not log.parent.is_dir() or claim.exists() or log.exists():
        raise ValueError('Receipt or claim exists, refusing a new submission')
    summary = dict(bridge=digest(bridge), driver=digest(driver), node=NODE, model=lab['NINE'],
                   source=sp.check_output(['git','rev-parse','HEAD'],cwd=repo,text=True).strip(),
                   scope='temporary personal profiles, real bridge, loopback SSH, no UI or billing')
    if daemon:
        from daemon_recovery import check
        summary['daemon'] = digest(daemon)
    marks = []
    with tempfile.TemporaryDirectory(dir='/private/tmp', prefix='oa-goal-') as folder:
        tmp=Path(folder)
        env.update(ORANGE_OWNED_FIXTURE=folder, ORANGE_OWNED_BRIDGE=str(bridge),
                   HOME=folder, DART_SUPPRESS_ANALYTICS='true')
        if workflow:
            runner = APP/'macos/Runner'
            sources = [runner/name for name in ('PersonalAttachment.swift','OfficeReader.swift','ResearchOffice.swift')]
            sources.append(ROOT/'scripts/check-reading-export.swift')
            summary['export_sources'] = {path.name:digest(path) for path in sources}
            sp.run(['swiftc','-module-cache-path',tmp/'swift',*sources,'-o',tmp/'check-export'],
                   env=env,check=True,timeout=120)

        def client(phase):
            assert digest(bridge)==summary['bridge'] and digest(driver)==summary['driver']
            result=sp.run([tools['dart'],'--packages=.dart_tool/package_config.json',driver,phase],
                          env=env,cwd=APP,capture_output=True,text=True,timeout=225 if phase=='initial' else 150)
            if result.returncode:
                # Never include raw native errors, endpoint credentials or answers.
                stage = re.search(r'Bad state: (?:workflow|guided): ([a-zA-Z0-9_ ]{1,64})$',result.stderr,re.M)
                raise RuntimeError('Dart verification failed in phase '+phase+
                                   (' at '+stage[1] if stage and (workflow or guided) else ''))
            line,=[v for v in result.stdout.splitlines() if v.startswith(prefix)]
            marks.append(line)
            print(line,flush=True)

        client('probe')
        sock=sp.check_output([ssh_tool,'open'],text=True,timeout=25).strip()
        host='jh@192.168.0.9'
        ssh=['/usr/bin/ssh','-F','/dev/null','-S',sock,'-T','-oBatchMode=yes',
             '-oProxyCommand=false','-oStrictHostKeyChecking=yes','-oForwardAgent=no']
        sp.run([*ssh,'-O','check',host],check=True,timeout=10)
        data=node.read_bytes()
        assert hashlib.sha256(data).hexdigest()==NODE
        command=shlex.join(['python3','-IBu','-c',trial['REMOTE'],str(len(data)),NODE,lab['NINE'],str(count)])
        with sp.Popen([*ssh,host,command],stdin=sp.PIPE,stdout=sp.PIPE) as remote:
            try:
                assert lab['receive'](remote).strip()==b'ready'
                remote.stdin.write(data)
                remote.stdin.flush()
                offer=json.loads(lab['receive'](remote,85))
                uri=urlsplit(offer['endpoint'])
                assert uri.scheme=='https' and uri.hostname=='127.0.0.1' and uri.port
                assert offer['model_sha256']==lab['NINE'] and len(offer['device'])==64
                (tmp/'pair.json').write_text(json.dumps(offer))
                def tunnel():
                    return lab['tunnel'](ssh,host,'-L',uri.port,uri.port)
                with claim.open('x') as f:
                    json.dump(summary,f)
                    f.flush()
                    os.fsync(f.fileno())
                if daemon:
                    assert digest(daemon)==summary['daemon']
                    summary['recovery']=check(daemon,tmp,lab['NINE'],client,tunnel)
                else:
                    with tunnel():
                        phases = ('initial','revise','reading') if workflow else ('submit','read')
                        if guided:
                            phases = ('submit', 'replan', 'finish')
                        for phase in phases:
                            client(phase)
                remote.stdin.write(b'finish\n')
                remote.stdin.flush()
                cleanup=lab['receive'](remote,85).decode().strip()
                assert cleanup==f'GPU_QUEUE 9B=true tasks={count} slot=idle grant=released peers=unchanged scratch=removed'
                print(cleanup,flush=True)
            finally:
                remote.stdin.close()
                if remote.wait(timeout=80)!=0:
                    raise RuntimeError('Temporary node cleanup not confirmed')
        if workflow:
            exported=sp.run([tmp/'check-export'],cwd=tmp,env=env,capture_output=True,text=True,timeout=30)
            assert exported.returncode==0 and exported.stdout.strip()=='EXPORT docx xlsx pptx pdf readback=true overwrite=denied'
            summary['export'] = exported.stdout.strip()
            print(summary['export'],flush=True)
    assert len(marks)==(4 if daemon or workflow or guided else 3)
    with log.open('x') as f:
        json.dump(dict(summary,verified=marks,cleanup=cleanup),f,indent=2)
        f.write('\n')


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--bridge',type=Path,required=True)
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--daemon',type=Path,help='Run the independent background queue recovery scenario instead')
    mode.add_argument('--revision-reading',action='store_true',help='Six synthetic requests and four temporary report exports')
    mode.add_argument('--guided',action='store_true',help='Three foreground calls, two reopens, one bounded tail revision')
    parser.add_argument('--receipt',type=Path,required=True)
    parser.add_argument('--live-9b',action='store_true',required=True)
    run(parser.parse_args())
