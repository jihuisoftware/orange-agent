#!/usr/bin/env python3.12
"""Real private 0.5B code generation, isolated tests, approval, rollback and failure checks."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from environment import ROOT, tool_environment

GOAL = ('Normalize labels by trimming whitespace and converting to lowercase. '
        'A label needs review if and only if it is empty after trimming.')


def run(binary, project, env):
    def call(action, *args, code=0, goal=GOAL, **variables):
        proc = subprocess.run([binary, action, project, *args], env=dict(env, **variables),
                              cwd=project.parent, timeout=405, capture_output=True,
                              input=goal+'\n', text=True)
        if proc.returncode != code:
            raise RuntimeError(f'{action} returned {proc.returncode}, expected {code}\n'
                               f'{proc.stderr[-900:]}\n{proc.stdout[-600:]}')
        return proc.stdout

    def files():
        return {p.relative_to(project).as_posix(): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in project.rglob('*') if p.is_file() and p.name != 'orange-project.json'}

    def report():
        return json.loads((project/'orange-project.json').read_bytes())

    before = files()
    call('code', code=2, goal='bad\nrequest')
    call('code', code=2, ORANGE_CODER_GGUF=str(project/'missing.gguf'))
    assert before == files() and not (project/'orange-project.json').exists()
    call('code')
    r = report()
    assert r['version'] == 2 and r['phase'] == 'proposed' and r['coding']['goal'] == GOAL
    assert (r['baseline']['passed'], r['baseline']['failed']) == (1, 2)
    assert (r['verified']['passed'], r['verified']['failed']) == (3, 0)
    assert r['diff'].count('diff --git ')==2 and r['coding']['steps'][-1]['state']=='verified'
    assert r['files']==before==files() and 2 <= r['attempts'] <= 12
    digest = r['receipt']
    assert GOAL in call('status')
    call('apply', '0'*64, code=2)
    test = next(p for p in project.rglob('*') if p.is_file() and p.parent.name in ('tests','test'))
    old = test.read_bytes()
    test.write_bytes(old + b'\n')
    call('apply', digest, code=2)
    test.write_bytes(old)
    assert files() == before
    call('apply', digest)
    applied = report()
    assert applied['phase']=='applied' and applied['verified']['passed']==3
    assert applied['coding']==r['coding']
    assert applied['files']==files()
    changed = {name for name, sha in files().items() if sha!=before[name]}
    assert changed == ({'src/label.rs','src/review.rs'} if project.name=='rust'
                       else {'lib/label.dart','lib/review.dart'})
    call('apply', digest, code=2)
    undo = applied['receipt']
    call('rollback', digest, code=2)
    call('rollback', undo)
    assert report()['phase']=='reverted' and report()['verified']['failed']==2
    assert files()==before
    call('rollback', undo, code=2)
    assert 'no active change' in call('status')
    print(json.dumps(dict(language=project.name, model=r['coding']['model_sha256'],
                          trials=[t['state'] for t in r['coding']['steps']],
                          before='1/3', after='3/3', files=sorted(changed),
                          stale_refused=True, replay_refused=True, restored=True)),flush=True)


def main():
    if not __debug__:
        raise RuntimeError('requires assertions')
    parser = argparse.ArgumentParser()
    parser.add_argument('--runtime',type=Path,required=True)
    parser.add_argument('--binary',type=Path,default=ROOT/'target/debug/examples/orange-project')
    args=parser.parse_args()
    runtime=args.runtime.resolve(strict=True)
    env, tools=tool_environment()
    os.umask(0o077)
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-coding-test-') as folder:
        root=Path(folder)
        (root/'home').mkdir()
        env.update(HOME=str(root/'home'),ORANGE_EXPORT_REPORT='1',
                   ORANGE_CARGO=str(tools['cargo'].resolve()),
                   ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve()),
                   ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
                   ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))
        for lang in ['rust','dart']:
            project=root/lang
            shutil.copytree(ROOT/'examples/project-coding'/lang,project)
            run(args.binary.resolve(strict=True),project,env)


if __name__=='__main__':
    main()
