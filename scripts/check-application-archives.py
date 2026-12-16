"""Exercise the packaged tool offline without touching the original archives or fixture."""
from pathlib import Path
import argparse
import hashlib
import json
import os
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def inventory(root):
    return {p.relative_to(root): hashlib.sha256(p.read_bytes()).hexdigest()
            for p in root.rglob('*') if p.is_file()}


def check(kit, scratch):
    source = kit/'application'
    assert inventory(source)==inventory(ROOT/'examples/project-application')
    before = inventory(source)
    project = scratch/'project'
    archives = scratch/'archives'
    shutil.copytree(source,project)
    shutil.copytree(kit/'archives',archives)
    pins = json.loads((ROOT/'config/cargo-offline.json').read_bytes())
    assert pins==json.loads((archives/'approved.json').read_bytes()) and len(pins)==7
    assert {p.stem for p in archives.glob('*.crate')}==set(pins)
    for name,digest in pins.items():
        assert hashlib.sha256((archives/(name+'.crate')).read_bytes()).hexdigest()==digest
    records=json.loads((archives/'notices.json').read_bytes())
    assert {r['name']+'-'+r['version']:r['registry_checksum'] for r in records}==pins
    for row in records:
        assert row['notice_files'] and all((kit/n).is_file() for n in row['notice_files'])
    home=scratch/'home'
    home.mkdir()
    env=dict(os.environ, HOME=str(home))
    for k in ('ORANGE_CRATE_DIR','ORANGE_EXPORT_REPORT','ORANGE_CODER_GGUF'):
        env.pop(k,None)

    def exercise(needle):
        result=subprocess.run([kit/'Orange-Project.command','check',project],env=env,cwd=scratch,
                              text=True,capture_output=True,timeout=90)
        output=result.stdout+result.stderr
        assert result.returncode!=0 and needle in output,(result.returncode,output[-260:])
        assert inventory(project)==before
        return output

    # The example intentionally starts with one failing behaviour test.
    original=exercise('passed=4 failed=1')
    assert original.count('test query_value ... ok')==2 and 'Running unittests src/main.rs' in original
    assert 'Running query/tests/rules.rs' in original and 'Running tests/rules.rs' in original
    env['ORANGE_CRATE_DIR']=str(archives)
    key='percent-encoding-2.3.2'
    indirect=archives/(key+'.crate')
    data=indirect.read_bytes()
    indirect.unlink()
    assert 'Running ' not in exercise('missing offline archive '+key)
    indirect.write_bytes(data[:-1]+bytes([data[-1]^1]))
    assert 'Running ' not in exercise('locked checksum mismatch for '+key)
    indirect.unlink()
    indirect.symlink_to(kit/'archives'/indirect.name)
    assert 'Running ' not in exercise('missing offline archive '+key)
    indirect.unlink()
    indirect.write_bytes(data)
    assert exercise('passed=4 failed=1').count('test query_value ... ok')==2
    assert inventory(source)==before
    print('APP_ARCHIVES locked=7 notices=7 indirectMissing=true modifiedDenied=true symlinkDenied=true restored=true')


if __name__=='__main__':
    if not __debug__:raise RuntimeError('assertions required')
    parser=argparse.ArgumentParser()
    parser.add_argument('package',type=Path)
    package=parser.parse_args().package.resolve(strict=True)
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix='oa-app-deps-',dir='/private/tmp') as tmp:
        check(package,Path(tmp))
