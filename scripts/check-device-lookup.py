"""Use an existing verified SSH socket and the unchanged build 101 GPU node.
Only the synthetic lookup request is sent, including tool instructions. The
target project is a local read-only fixture created from the desktop commit.
"""
import argparse
import json
import os
from pathlib import Path
import re
import runpy
import selectors
import shlex
import socket
import subprocess
import tarfile
import tempfile

from environment import APP, ROOT, tool_environment


def main():
    if not __debug__:
        raise RuntimeError("Assertions required")
    parser = argparse.ArgumentParser()
    parser.add_argument('--socket', type=Path, required=True)
    parser.add_argument('--host', required=True)
    parser.add_argument('--execution', type=Path, required=True)
    parser.add_argument('--bridge',type=Path,default=ROOT/'target/debug/liborange_desktop_bridge.dylib')
    parser.add_argument('--natural', action='store_true', help='Withhold all symbol and file names')
    args = parser.parse_args()
    assert args.socket.is_socket() and args.socket.stat().st_uid == os.getuid()
    assert re.fullmatch('[a-z0-9_-]+@[A-Za-z0-9.-]+',args.host)
    spec=json.loads((args.execution/'evidence/v30-session/inputs.json').read_bytes())
    script=runpy.run_path(str(args.execution/'studio_device_9b_live.py'))['REMOTE']
    env,tools=tool_environment()
    os.umask(0o077)
    ssh=['ssh','-T','-F','/dev/null','-S',str(args.socket),'-o','BatchMode=yes',
         '-o','StrictHostKeyChecking=yes','-o','ForwardAgent=no']
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-desk-case-') as folder:
        base=Path(folder)
        with tempfile.TemporaryFile() as archive:
            subprocess.run(['git','-C',ROOT,'archive','HEAD'],stdout=archive,check=True)
            archive.seek(0)
            with tarfile.open(fileobj=archive) as tf:
                tf.extractall(base/'source',filter='data')
        env.update(OA_DESK_ROOT=folder,OA_DESK_BRIDGE=str(args.bridge.resolve(strict=True)),
                   OA_REMOTE_MODEL=spec['nine'],OA_LIVE_LOOKUP='1',OA_NATURAL_LOOKUP='1' if args.natural else '0')
        with socket.socket() as s:
            s.bind(('127.0.0.1',0))
            port=str(s.getsockname()[1])
        link=['-L',f'127.0.0.1:{port}:127.0.0.1:{port}',args.host]
        subprocess.run([*ssh,'-O','forward',*link],check=True)
        try:
            cmd=shlex.join(['python3','-I','-u','-c',script,port,spec['linux_files']['node'],
                            spec['linux']['id'],spec['version'],'1'])
            with subprocess.Popen([*ssh,args.host,cmd],stdin=subprocess.PIPE,stdout=subprocess.PIPE) as proc:
                try:
                    with selectors.DefaultSelector() as sel:
                        sel.register(proc.stdout,selectors.EVENT_READ)
                        assert sel.select(52)
                    offer=proc.stdout.readline(20000)
                    assert json.loads(offer)['endpoint']=='https://127.0.0.1:'+port
                    (base/'pair.json').write_bytes(offer)
                    result=subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test',
                        '--no-pub','--reporter','expanded','acceptance/project_desk_test.dart','--name',
                        'approved device selects one authorized local lookup'],env=env,cwd=APP,timeout=260,
                        stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
                    for line in result.stdout.splitlines():
                        if line.startswith(('LOOKUP_LIVE ','LOOKUP_CHOICE ')) or 'All tests passed!' in line:
                            print(line)
                        elif result.returncode and any(w in line for w in (
                                'Expected:', 'Actual:', 'Missing ', 'No lookup.', 'EXCEPTION',
                                'Error:','No stable','thrown','overflowed','project_desk_test.dart:')):
                            print(re.sub(r'OA1-[0-9]+-[a-f0-9]+','[redacted]',line)[:220])
                    result.check_returncode()
                    choices=['rust_symbol','rust_candidates'] if args.natural else ['rust_symbol']
                    assert any(f'LOOKUP_LIVE previews=2 submissions=1 history=0 tool={tool} replayDenied=true located=true' in result.stdout for tool in choices)
                finally:
                    proc.stdin.close()
                    assert proc.wait(timeout=48)==0
                assert proc.stdout.read().strip()==b'GPU_IDLE revoked=1 jobs=1 retained=0 existingPeersPreserved=true'
        finally:
            subprocess.run([*ssh,'-O','cancel',*link],check=True)
    print('PASS local UI, real 9B, one decision, GPU idle, original peers preserved')


if __name__=='__main__':
    main()
