"""Recover two injected wrapper regressions on the full locked heck crate, offline."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import tomllib

from environment import ROOT, tool_environment
from project_review_case import review

DIGEST = '2304e00983f87ffb38b55b444b5e3b60a884b5d30c0fca7d82fe33449bbe55ea'
REV = '070693322aee7c5c7fbee7c9964bf8d7d3a29c96'
GOAL = ('Make to_kebab_case use its own lowercase hyphenated display wrapper. '
        'Make to_snake_case use its own lowercase underscore-separated display wrapper.')
FILES = {'src/kebab.rs': 'AsKebabCase', 'src/snake.rs': 'AsSnakeCase'}
PRIVATE = '''use heck::{ToSnakeCase, ToKebabCase, ToSnekCase, ToTitleCase};
#[test]
fn independent_boundaries() {
    for (source, words) in [
        ("", ""), ("9Limes", "9limes"), ("HTTPServer__IO", "http|server|io"),
        ("Orange----Agent", "orange|agent"), ("...café/茶 茶!", "café|茶|茶"),
        ("Foo\\tBar\\nBaz", "foo|bar|baz"), ("a1b2c", "a1b2c")
    ] {
        assert_eq!(source.to_snake_case(), words.replace('|', "_"));
        assert_eq!(source.to_snek_case(), source.to_snake_case());
        assert_eq!(source.to_kebab_case(), words.replace('|', "-"));
    }
    assert_eq!("orange-agent".to_title_case(), "Orange Agent");
}
'''


def sha(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def prepare(crate, project):
    pin, = [p for p in tomllib.loads((ROOT.parents[1]/'Cargo.lock').read_text())['package']
            if (p['name'], p['version']) == ('heck', '0.5.0')]
    assert not crate.is_symlink() and pin['checksum'] == sha(crate) == DIGEST
    (project/'src').mkdir(parents=True)
    prefix = 'heck-0.5.0/'
    with tarfile.open(crate) as archive:
        def read(path):
            member = archive.getmember(prefix+path)
            assert member.isfile() and member.size < 131072
            return archive.extractfile(member).read()
        assert json.loads(read('.cargo_vcs_info.json'))['git']['sha1'] == REV
        names = [m.name.removeprefix(prefix) for m in archive if m.name.endswith('.rs')]
        assert len(names) == 9
        for name in names + ['LICENSE-MIT', 'LICENSE-APACHE', 'README.md', 'CHANGELOG.md']:
            assert name.split('/') == ['src', Path(name).name] or name == Path(name).name
            (project/name).write_bytes(read(name))
        (project/'Cargo.toml').write_bytes(read('Cargo.toml.orig'))
    (project/'Cargo.lock').write_text('version = 4\n\n[[package]]\nname = "heck"\nversion = "0.5.0"\n')
    clean = inventory(project)
    for path, wrapper in FILES.items():
        f = project/path
        old = f.read_text()
        assert old.count(wrapper+'(self)') == 1
        f.write_text(old.replace(wrapper+'(self)', 'crate::AsTitleCase(self)'))
    return clean


def inventory(root):
    return {str(p.relative_to(root)): sha(p) for p in root.rglob('*')
            if p.is_file() and p.name != 'orange-project.json'}


def run(args, base):
    project = base/'library'
    original = prepare(args.crate, project)
    before = inventory(project)
    exe = args.binary.resolve(strict=True)
    runtime = args.runtime.resolve(strict=True)
    env, tools = tool_environment()
    (base/'home').mkdir()
    env.update(HOME=str(base/'home'), ORANGE_CARGO=str(tools['cargo'].resolve()),
               ORANGE_EXPORT_REPORT='1', ORANGE_LLAMA_SERVER=str(runtime/'build/bin/llama-server'),
               ORANGE_CODER_GGUF=str(runtime/'v02-coder/qwen2.5-coder-0.5b-instruct-q4_k_m.gguf'))

    def call(action, *values, root=project, expected=0):
        result = subprocess.run([exe, action, root, *values], cwd=base, env=env, input=GOAL+'\n',
                                text=True, capture_output=True, timeout=420)
        report = root/'orange-project.json'
        if result.returncode != expected:
            print(result.stdout[-550:], result.stderr[-550:])
            if report.is_file():
                print((json.loads(report.read_bytes()).get('coding') or {}).get('steps'))
            raise RuntimeError((action, result.returncode))
        if expected != 2:
            return json.loads(report.read_bytes())

    baseline = call('check', expected=1)['baseline']
    passed, failed = baseline['passed'], baseline['failed']
    print('original suite on regression', passed, failed, flush=True)
    assert (passed, failed) == (77, 34)
    proposal = call('code')
    assert proposal['phase'] == 'proposed' and inventory(project) == before
    trace = proposal['coding']['steps']
    print(json.dumps(trace), flush=True)
    assert {s['path'] for s in trace if s['state'] in ('improved', 'verified')} == set(FILES)
    assert [(s['method'], s['state'], s['passed']) for s in trace] == [
        ('model_expression', 'improved', 88), ('model_expression', 'verified', 111)]
    assert proposal['verified']['passed'] == passed + failed and not proposal['verified']['failed']
    call('apply', '0'*64, expected=2)
    assert inventory(project) == before
    file = project/'src/title.rs'
    old = file.read_bytes()
    file.write_bytes(old+b'\n// unrelated edit\n')
    drift = inventory(project)
    call('apply', proposal['receipt'], expected=2)
    assert inventory(project) == drift
    file.write_bytes(old)
    applied = call('apply', proposal['receipt'])
    assert applied['phase'] == 'applied' and inventory(project) == original
    call('apply', proposal['receipt'], expected=2)
    assert inventory(project) == original
    extra = base/'independent'
    shutil.copytree(project, extra, ignore=shutil.ignore_patterns('orange-project.json'))
    (extra/'tests').mkdir()
    (extra/'tests/held_out.rs').write_text(PRIVATE)
    checks = call('check', root=extra)['baseline']
    assert checks['passed'] == passed + failed + 1 and checks['failed'] == 0
    undo = call('rollback', applied['receipt'])
    assert undo['phase'] == 'reverted' and inventory(project) == before
    assert undo['verified']['failed'] == failed
    if args.bridge:
        review(exe, project, args.bridge, env, tools, GOAL, original, formatter=True)
    print(json.dumps(dict(crate='heck-0.5.0', archive=DIGEST, revision=REV,
                          injected=True, passed=passed, failed=failed, verified=passed+failed,
                          independent=checks['passed'], restored=True, steps=trace)))


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    for option in ('binary', 'runtime', 'crate'):
        parser.add_argument('--'+option, required=True, type=Path)
    parser.add_argument('--bridge', type=Path)
    if not __debug__:
        raise RuntimeError('assertions required')
    with tempfile.TemporaryDirectory(prefix='oa-formatter-', dir='/private/tmp') as tmp:
        run(parser.parse_args(), Path(tmp))
