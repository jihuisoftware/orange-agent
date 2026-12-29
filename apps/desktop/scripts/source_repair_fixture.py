"""One synthetic personal package. No input paths or model in the offline check."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from environment import ROOT, APP, tool_environment


def prepare(root, env, *, bridge=None, runner=None):
    repo=root/'order'
    (repo/'src').mkdir(parents=True)
    (repo/'tests').mkdir()
    (root/'runner').mkdir()
    (repo/'pyproject.toml').write_text('[project]\nname="calculator"\nversion="1.0.0"\n')
    (repo/'src/line.py').write_text('def line_total(quantity, unit_price):\n    return quantity\n')
    (repo/'src/discount.py').write_text('def amount_due(subtotal, discount):\n    return subtotal\n')
    (repo/'src/private.py').write_text('# [local-only]\ndef private_fixture(value):\n    return value + 8\n')
    # Imported implementations must win over homonyms in unrelated modules.
    for i in range(20):
        (repo/'src'/f'archive_{i}.py').write_text(
            'def line_total(quantity, unit_price):\n    return quantity + 713\n'
            'def amount_due(subtotal, discount):\n    return subtotal - 713\n')
    (repo/'tests/test_order.py').write_text("""import unittest
from line import line_total
from discount import amount_due

class Order(unittest.TestCase):
    def test_order(self):
        self.assertEqual(amount_due(line_total(3, 120), 50), 310)
    def test_without_discount(self):
        self.assertEqual(amount_due(line_total(2, 25), 0), 50)
    def test_empty(self):
        self.assertEqual(amount_due(line_total(0, 99), 0), 0)
""")
    env.update(ORANGE_OWNED_FIXTURE=str(root),ORANGE_PYTHON=str(Path(sys.executable).resolve(strict=True)),
               ORANGE_OWNED_BRIDGE=str((bridge or ROOT/'target/debug/liborange_desktop_bridge.dylib').resolve(strict=True)),
               ORANGE_BATCH_RUNNER=str((runner or ROOT/'target/debug/examples/orange-project').resolve(strict=True)))
    return snapshot(root)


def snapshot(root):
    repo=root/'order'
    return {f.relative_to(repo):f.read_bytes() for f in repo.rglob('*') if f.is_file()}


def main():
    if sys.argv[1:] or not __debug__ or not os.getenv('ORANGE_CODEX_BIN'):
        raise ValueError('Offline check requires the pinned local Codex helper')
    os.umask(0o077)
    env,tools=tool_environment()
    with tempfile.TemporaryDirectory(prefix='oa-source-repair-',dir='/private/tmp') as folder:
        root=Path(folder)
        original=prepare(root,env)
        subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
            '--reporter','expanded','--dart-define=ORANGE_CODEX_PREVIEW=true',
            'acceptance/source_device_test.dart'],cwd=APP,env=dict(env,OA_BATCH_PHASE='preflight'),check=True,timeout=400)
        assert snapshot(root)==original


if __name__=='__main__':
    main()
