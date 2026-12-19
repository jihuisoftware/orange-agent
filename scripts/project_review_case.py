"""Isolated, checksum-checked project review, common to real Rust fixtures."""
import hashlib
import json
import tomllib
from pathlib import Path
import shutil
import subprocess
import tempfile

from environment import APP, tool_environment


def review(exe, project, bridge, env, tools, goal, after, *, formatter=False, blind=False, external=None):
    """Run the real desktop panel and launcher with a fresh private copy."""
    with tempfile.TemporaryDirectory(prefix='oa-desk-case-',dir='/private/tmp') as tmp:
        base=Path(tmp)
        kit=base/'tool'
        kit.mkdir()
        (base/'home').mkdir()
        source=exe.parent
        subprocess.run(['shasum','-a','256','-c','SHA256SUMS'],cwd=source,
                       stdout=subprocess.DEVNULL,check=True)
        for name in ('orange-project','Orange-Project.command','PROGRAMS.sha256'):
            shutil.copy2(source/name,kit/name)
        for name in ('archives','bin'):
            shutil.copytree(source/name,kit/name)
        if external is not None and (project/'Cargo.toml').exists():
            # The lock is fixed before analysis. Never copy Cargo config, index
            # or credentials. Only approved, checksum-matching dependencies.
            for pkg in tomllib.loads((project/'Cargo.lock').read_text())['package']:
                if 'source' not in pkg:continue
                name=pkg['name']+'-'+pkg['version']+'.crate'
                assert Path(name).name==name and not name.startswith('.')
                archive=Path(env['ORANGE_CRATE_DIR'])/name
                assert not archive.is_symlink() and hashlib.sha256(archive.read_bytes()).hexdigest()==pkg['checksum']
                shutil.copyfile(archive,kit/'archives'/name)
        shutil.copytree(project,kit/'application',ignore=shutil.ignore_patterns('orange-project.json'))
        ui,_=tool_environment()
        ui.pop('ORANGE_EXPORT_REPORT',None)
        ui.update(OA_DESK_ROOT=str(base),OA_DESK_BRIDGE=str(bridge.resolve(strict=True)),
                  OA_REPLAN_TASK=goal,OA_REPLAN_LANGUAGE='blind' if blind else 'formatter' if formatter else 'method-inputs',
                  ORANGE_CARGO=env['ORANGE_CARGO'],ORANGE_CRATE_DIR=str(kit/'archives'),
                  ORANGE_CODER_GGUF=env['ORANGE_CODER_GGUF'],ORANGE_LLAMA_SERVER=env['ORANGE_LLAMA_SERVER'])
        if (project/'pubspec.yaml').exists():
            ui.update(ORANGE_DART=str(Path(env['ORANGE_DART']).resolve(strict=True)))
        if external is not None:
            ui.update(OA_REPLAN_LANGUAGE='external',OA_EXPECTED_REVIEW=json.dumps(external))
        subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                        '--reporter','expanded','acceptance/project_desk_test.dart',
                        '--name','Review external project by behavior' if external is not None else
                        'Rust blind diff export from an unchanged library' if blind else
                        'Rust display wrappers on the published formatter crate' if formatter else
                        'Rust associated methods on the published parser crate'],
                       cwd=APP,env=ui,timeout=420,check=True)
        actual=base/'verified'
        assert actual.is_dir()
        assert {p.relative_to(actual).as_posix():hashlib.sha256(p.read_bytes()).hexdigest()
                for p in actual.rglob('*') if p.is_file()}==after
        assert not (kit/'application/orange-project.json').exists()
