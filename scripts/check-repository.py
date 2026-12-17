"""Opt-in live public API acceptance with a disposable local 0.5B model host."""
import argparse
import os
from pathlib import Path
import runpy
import subprocess
import tempfile

from environment import APP, ROOT, tool_environment


def exercise(root, args):
    env, tools = tool_environment()
    env.update(ORANGE_REPOSITORY_PUBLIC_TEST=args.provider, ORANGE_REPOSITORY_PROFILE=str(root/'client'),
               ORANGE_REPOSITORY_BRIDGE=str(args.bridge.resolve(strict=True)))
    result = subprocess.run([tools['flutter'], '--no-version-check', '--suppress-analytics', 'test',
                             '--no-pub', '--reporter', 'expanded', '--concurrency=1',
                             'acceptance/repository_read_test.dart','acceptance/repository_window_test.dart'],
                            cwd=APP, env=env, capture_output=True, text=True, timeout=480)
    for line in result.stdout.splitlines():
        if line.startswith('PUBLIC_'):
            print(line[:160], flush=True)
        elif result.returncode and any(tag in line for tag in (
                'REPOSITORY_', 'repository_window_test.dart:', 'read_file ', 'Expected:', 'Actual:', '无法连接仓库','建立安全连接','读取范围',
                '访问被拒绝','限制请求','读取超时')):
            print(line[-155:],flush=True)
    assert result.returncode == 0 and 'All tests passed!' in result.stdout
    assert 'PUBLIC_SUMMARY local=true grounded=true replayDenied=true' in result.stdout
    assert 'PUBLIC_WINDOW repo=true file=true approvedSummary=true cleared=true' in result.stdout
    assert f'PUBLIC_{args.provider.upper()} actions=6 accounts=0 writes=0' in result.stdout
    markers=[b'gitlab-org/cli',b'gitlab cli',b'octocat/hello-world', b'rust-lang/rust', b'hello world!']
    databases=0
    for file in (root/'client').rglob('*'):
        if file.is_file() and 'service' not in file.parts:
            assert not file.is_symlink() and file.stat().st_size <= 16*1024*1024
            if file.suffix in ('.sqlite','.db'):
                databases+=1
            data=file.read_bytes().lower()
            assert not any(marker in data for marker in markers)
    assert databases>0
    print('PUBLIC_PRIVACY noStoredSourceMarkers=true databases='+str(databases))


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('assertions required')
    parser=argparse.ArgumentParser()
    for name in ['bridge','runtime','model-host']:
        parser.add_argument('--'+name,type=Path,required=True)
    parser.add_argument('--provider',choices=['github','gitlab'],required=True)
    parser.add_argument('--public-read',action='store_true',required=True)
    args=parser.parse_args()
    args.references=False
    args.gateway=False
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='oa-gh-',dir='/private/tmp') as folder:
        runpy.run_path(str(ROOT/'scripts/check-chat.py'))['local'](Path(folder),args,run_case=exercise)
    print('PUBLIC_MODEL stopped=true')
