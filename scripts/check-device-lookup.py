"""Use an existing verified SSH socket and the unchanged build 101 GPU node.
Product mode additionally requires an out-of-band match to the exact reviewed preview.
The target project is a disposable archive of the desktop commit.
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
    parser.add_argument('--repair',action='store_true')
    parser.add_argument('--chain',action='store_true',help='Plan and repair from one Chinese request')
    parser.add_argument('--recover',action='store_true',help='Reject an incomplete suggestion, then pause and resume the 9B repair')
    parser.add_argument('--product',type=Path,help='Empty private directory for reviewing the exact product payload')
    parser.add_argument('--memory',action='store_true',help='Independent real device headings case in --product mode')
    parser.add_argument('--uncertain',action='store_true',help='Unseen personal task recovery guidance in --product mode')
    parser.add_argument('--pause-labels',action='store_true',help='Distinguish local and remote paused states in --product mode')
    args = parser.parse_args()
    assert not args.pause_labels or args.product and not (args.memory or args.uncertain)
    assert not args.uncertain or args.product and not args.memory
    assert not args.memory or args.product
    if args.product: args.chain=True
    assert not (args.chain and args.recover)
    if args.recover: args.repair=True
    expected=2 if args.chain else 1
    if args.chain: args.repair=True
    assert not (args.natural and args.repair)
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
        if args.repair:
            harness=runpy.run_path(str(ROOT/'scripts/check-scope.py'))
            repo=base/'repo'
            (base/'home').mkdir(mode=0o700)
            if args.product:
                # A real, unmodified checkout. Only add a regression test.
                gate=args.product.resolve(strict=True)
                assert gate.is_dir() and gate.stat().st_uid==os.getuid()
                assert gate.stat().st_mode&0o077==0 and not list(gate.iterdir())
                with tempfile.TemporaryFile() as archive:
                    subprocess.run(['git','-C',ROOT,'archive','HEAD'],stdout=archive,check=True)
                    archive.seek(0)
                    with tarfile.open(fileobj=archive) as tf:
                        tf.extractall(repo,filter='data')
                if args.pause_labels:
                    with (repo/'apps/desktop/test/pause_labels_test.dart').open('x') as test:
                        test.write((ROOT/'scripts/pause-labels.dart.in').read_text())
                    (base/'holdout.dart').write_bytes((ROOT/'scripts/pause-independent.dart.in').read_bytes())
                    env['OA_PAUSE_CASE']='1'
                elif args.uncertain:
                    with (repo/'apps/desktop/test/uncertain_actions_test.dart').open('x') as test:
                        test.write((ROOT/'scripts/uncertain-actions.dart.in').read_text())
                    (base/'holdout.dart').write_bytes((ROOT/'scripts/uncertain-independent.dart.in').read_bytes())
                    env['OA_UNCERTAIN_CASE']='1'
                elif args.memory:
                    source=(ROOT/'scripts/memory-heading.dart.in').read_text()
                    with (repo/'apps/desktop/test/memory_heading_test.dart').open('x') as test:
                        test.write(source.replace('__CASES__','1280, 256, null'))
                    (base/'holdout.dart').write_text(source.replace('__CASES__','null, 0, 17, 2049, 8191'))
                    env['OA_MEMORY_CASE']='1'
                else:
                    source=(ROOT/'scripts/port-entry.dart.in').read_text()
                    with (repo/'apps/desktop/test/port_entry_test.dart').open('x') as test:
                        test.write(source.replace('__CASES__',"'12a34', '543210'"))
                    (base/'holdout.dart').write_text(source.replace('__CASES__',
                        "'43148!', '-5555', '１２1024', '123456', '1.234', ' 1234'"))
                env['OA_REVIEW_DIR']=str(gate)
                print('PRODUCT original='+subprocess.check_output(
                    ['git','-C',ROOT,'rev-parse','HEAD'],text=True).strip(),flush=True)
            else:
                harness['setup'](repo)
                # Only these generated lines and the synthetic assertions are
                # in the dependency closure. Never transmit a workspace file.
                lib=repo/'apps/desktop/lib'
                (lib/'owned_task_status.dart').write_text(
                    "String taskStateLabel(String s) => s == 'unconfirmed' ? '未记录' : s;\n")
                (lib/'run_phase.dart').write_text(
                    "String phaseLabel(String s) => s == 'recovery_required' ? '未记录' : '已完成';\n")
            initial=harness['snapshot'](repo)
            env.update(OA_RECOVER_REPAIR='1' if args.recover else '0',OA_CHAIN='1' if args.chain else '0',OA_SCOPE_CASE='1',OA_REPAIR_DEVICE='1',
                       OA_SYMBOL_HELPER=str(ROOT/'target/debug/examples/orange-project'),
                       ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()))
        else:
            with tempfile.TemporaryFile() as archive:
                subprocess.run(['git','-C',ROOT,'archive','HEAD'],stdout=archive,check=True)
                archive.seek(0)
                with tarfile.open(fileobj=archive) as tf:
                    tf.extractall(base/'source',filter='data')
        env.update(OA_DESK_ROOT=folder,OA_DESK_BRIDGE=str(args.bridge.resolve(strict=True)),
                   OA_REMOTE_MODEL=spec['nine'],OA_LIVE_LOOKUP='0' if args.repair else '1',OA_NATURAL_LOOKUP='1' if args.natural else '0')
        with socket.socket() as s:
            s.bind(('127.0.0.1',0))
            port=str(s.getsockname()[1])
        link=['-L',f'127.0.0.1:{port}:127.0.0.1:{port}',args.host]
        subprocess.run([*ssh,'-O','forward',*link],check=True)
        try:
            cmd=shlex.join(['python3','-I','-u','-c',script,port,spec['linux_files']['node'],
                            spec['linux']['id'],spec['version'],str(expected)])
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
                        'bounded Flutter scope' if args.repair else 'approved device selects one authorized local lookup'],env=env,cwd=APP,timeout=260,
                        stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True)
                    for line in result.stdout.splitlines():
                        if line.startswith(('LOOKUP_LIVE ','LOOKUP_CHOICE ','SCOPE_UI ','DEVICE_REPAIR ')) or 'All tests passed!' in line:
                            print(line)
                        elif result.returncode and any(w in line for w in (
                                'Expected:', 'Actual:', 'Missing ', 'No lookup.', 'EXCEPTION',
                                'Error:','未通过','未完成','核对','复测','候选','No stable','thrown','overflowed','project_desk_test.dart:')):
                            print(re.sub(r'OA1-[0-9]+-[a-f0-9]+','[redacted]',line)[:220])
                    result.check_returncode()
                    choices=['rust_symbol','rust_candidates'] if args.natural else ['rust_symbol']
                    if args.repair:
                        if args.recover: assert 'rejectedLocal=true paused=true resumedOriginal=true' in result.stdout
                        assert 'DEVICE_REPAIR previews=2 submissions=1' in result.stdout
                        assert 'SCOPE_UI baseline=1/3 candidate=3/3' in result.stdout
                        assert initial==harness['snapshot'](repo)
                        if args.product:
                            assert 'independent=3/3' in result.stdout
                            print('PRODUCT restored',len(initial))
                    else:
                        assert any(f'LOOKUP_LIVE previews=2 submissions=1 history=0 tool={tool} replayDenied=true located=true' in result.stdout for tool in choices)
                finally:
                    proc.stdin.close()
                    assert proc.wait(timeout=48)==0
                assert proc.stdout.read().strip()==f'GPU_IDLE revoked=1 jobs={expected} retained=0 existingPeersPreserved=true'.encode()
        finally:
            subprocess.run([*ssh,'-O','cancel',*link],check=True)
    print(f'PASS local UI, real 9B, decisions={expected}, GPU idle, original peers preserved')


if __name__=='__main__':
    main()
