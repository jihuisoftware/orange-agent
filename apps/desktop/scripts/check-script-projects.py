"""Only ephemeral fixtures, no path to a user project or arbitrary program input."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

from environment import ROOT, APP, tool_environment
from project_typescript import prepare


def verify(ok, reason):
    if not ok:
        raise ValueError(reason)


def example(root, lang):
    if lang=="rust":
        shutil.copytree(ROOT/"examples/project-checks/rust",root)
        return
    (root/"src").mkdir(parents=True)
    (root/"tests").mkdir()
    if lang=="python":
        (root/"pyproject.toml").write_text('[project]\nname="shipping"\nversion="1.0.0"\n')
        (root/"src/shipping.py").write_text("def charge(items, unit):\n    return items + unit\n")
        (root/"tests/test_shipping.py").write_text("""import unittest
from shipping import charge

class Shipping(unittest.TestCase):
    def test_empty(self):
        self.assertEqual(charge(0, 500), 0)
    def test_order(self):
        self.assertEqual(charge(4, 200), 800)
""")
    elif lang=="typescript":
        (root/"package.json").write_text('{"name":"stock","type":"module","private":true}\n')
        (root/"src/stock.ts").write_text("export function remaining(stock: number, sold: number): number {\n  return stock + sold;\n}\n")
        (root/"tests/stock.test.ts").write_text("""import { test } from 'node:test';
import { strict as assert } from 'node:assert';
import { remaining } from '../src/stock.ts';
test('stock decreases', () => assert.equal(remaining(8, 3), 5));
test('empty stock', () => assert.equal(remaining(9, 9), 0));
""")
    else:
        raise ValueError(lang)


def coupled_example(root,lang,chain=False,blocked=False):
    """The same two assertions fail until BOTH files are corrected."""
    if lang=='dart':
        (root/'lib').mkdir(parents=True)
        (root/'test').mkdir()
        (root/'pubspec.yaml').write_text("name: basket\nenvironment:\n  sdk: ^3.0.0\n")
        (root/'lib/pricing.dart').write_text("int subtotal(int units, int cents) => units + cents;\n")
        (root/'lib/limit.dart').write_text("import 'dart:math';\nint charge(int value) => max(value, 250);\n")
        for name,n,cents,expected in [('small',2,18,36),('medium',3,20,60),('capped',20,50,250)]:
            (root/f'test/{name}_test.dart').write_text(
                "import 'package:basket/pricing.dart';\nimport 'package:basket/limit.dart';\n"
                f"void main() {{ if (charge(subtotal({n}, {cents})) != {expected}) throw StateError('unexpected price'); }}\n")
    elif lang=='rust':
        example(root,lang)
        (root/'src/product.rs').write_text('pub fn product(a:i32,b:i32)->i32 { a + b }\n')
        (root/'src/sum.rs').write_text('pub fn sum(value:i32)->i32 { value.max(250) }\n')
        (root/'tests/arithmetic.rs').write_text("""use demo::{sum,product};
#[test]
fn small(){ assert_eq!(sum(product(2,18)),36); }
#[test]
fn medium(){ assert_eq!(sum(product(3,20)),60); }
#[test]
fn capped(){ assert_eq!(sum(product(20,50)),250); }
""")
    else:
        (root/'src').mkdir(parents=True)
        (root/'tests').mkdir()
        if lang=='python':
            (root/'pyproject.toml').write_text('[project]\nname="basket"\nversion="1.0.0"\n')
            (root/'src/pricing.py').write_text('def subtotal(units, cents):\n    return units + cents\n')
            (root/'src/limit.py').write_text('def charge(value):\n    return max(value, 250)\n')
            (root/'tests/test_basket.py').write_text("""import unittest
from pricing import subtotal
from limit import charge

class Basket(unittest.TestCase):
    def test_small(self):
        self.assertEqual(charge(subtotal(2, 18)), 36)
    def test_medium(self):
        self.assertEqual(charge(subtotal(3, 20)), 60)
    def test_capped(self):
        self.assertEqual(charge(subtotal(20, 50)), 250)
""")
        else:
            (root/'package.json').write_text('{"name":"basket","type":"module","private":true}\n')
            (root/'src/pricing.ts').write_text('export function subtotal(units: number, cents: number): number {\n  return units + cents;\n}\n')
            (root/'src/limit.ts').write_text('export function charge(value: number): number {\n  return Math.max(value, 250);\n}\n')
            (root/'tests/basket.test.ts').write_text("""import { test } from 'node:test';
import { strict as assert } from 'node:assert';
import { subtotal } from '../src/pricing.ts';
import { charge } from '../src/limit.ts';
test('small', () => assert.equal(charge(subtotal(2, 18)), 36));
test('medium', () => assert.equal(charge(subtotal(3, 20)), 60));
test('capped', () => assert.equal(charge(subtotal(20, 50)), 250));
""")
    if chain and lang=='python':
        (root/'src/floor.py').write_text('def floor_total(amount):\n    return min(amount, 0)\n')
        (root/'tests/test_basket.py').write_text("""import unittest
from pricing import subtotal
from limit import charge
from floor import floor_total

class Basket(unittest.TestCase):
    def test_small(self):
        self.assertEqual(floor_total(charge(subtotal(2,18))), 36)
    def test_empty(self):
        self.assertEqual(floor_total(charge(subtotal(0,19))), 0)
    def test_capped(self):
        self.assertEqual(floor_total(charge(subtotal(20,50))), 250)
""")
    if blocked:
        changes={
            "python":{
                "src/pricing.py": ("units + cents", "(units * cents"),
                "src/limit.py": ("max(value, 250)", "min(value, 250"),
            },
            "typescript":{
                "src/pricing.ts": ("): number {\n  return units + cents;", "): string {\n  return units * cents;"),
                "src/limit.ts": ("): number {\n  return Math.max", "): string {\n  return Math.min"),
            },
            "rust":{
                "src/product.rs":("->i32 { a + b }","->bool { a * b }"),
                "src/sum.rs":("->i32 { value.max","->bool { value.min"),
            },
            "dart":{
                "lib/pricing.dart": ("int subtotal(int units, int cents) => units +", "String subtotal(int units, int cents) => units *"),
                "lib/limit.dart": ("int charge(int value) => max", "String charge(int value) => min"),
            },
        }
        for relative,(old,new) in changes[lang].items():
            path = root/relative
            initial = path.read_text()
            verify(initial.count(old)==1, 'fixture location changed')
            path.write_text(initial.replace(old,new))
    def git(*args):
        subprocess.run(['/usr/bin/git','-c','core.hooksPath=/dev/null',*args],cwd=root,check=True,
                       env={'HOME':str(Path.home()),'PATH':'/usr/bin:/bin','GIT_TERMINAL_PROMPT':'0'},
                       stdout=subprocess.DEVNULL,timeout=12)
    git('init','--quiet','--initial-branch=main','--template=')
    git('add','--','.')
    git('commit','--quiet','--no-gpg-sign','-m','Disposable basket fixture')


def snapshot(root):
    return {str(p.relative_to(root)):p.read_bytes() for p in root.rglob('*') if p.is_file()}


def main():
    args=argparse.ArgumentParser()
    args.add_argument('--desktop',action='store_true')
    args.add_argument('--node',type=Path,required=True)
    args.add_argument('--coupled',action='store_true')
    args.add_argument('--chain',action='store_true',help='Add a third interdependent Python source to the four-language check')
    args.add_argument('--panel',action='store_true',help='Exercise the Python repair panel, including approval and rollback')
    args.add_argument('--guided',action='store_true',help='Run through the session-bound diagnosis controller')
    args.add_argument('--compiler',action='store_true',help='Use real syntax and type errors before the first test run')
    a=args.parse_args()
    if a.guided and not a.coupled:args.error('--guided requires --coupled')
    if a.compiler and (not a.coupled or a.chain):args.error('--compiler requires --coupled without --chain')
    if a.panel and not a.chain:args.error('--panel requires --chain')
    if a.chain and not a.coupled:args.error('--chain requires --coupled')
    if a.coupled and not a.desktop: args.error('--coupled requires the complete desktop approval and Git check')
    os.umask(0o077)
    node=a.node.resolve(strict=True)
    verify(subprocess.check_output([node,'--version']).strip()==b'v22.23.2','use Node 22.23.2')
    verify(sys.version_info[:2]==(3,12),'use Python 3.12')
    env,tools=tool_environment()
    env['OA_GUIDED_DIAGNOSIS']='1' if a.guided else '0'
    exe=ROOT/'target/debug/examples/orange-project'
    with tempfile.TemporaryDirectory(dir='/private/tmp',prefix='oa-languages-') as name:
        folder=Path(name)
        files={}
        languages=['python'] if a.panel else ['python','typescript','rust']+(['dart'] if a.coupled else [])
        for lang in languages:
            repo=folder/lang
            if a.coupled: coupled_example(repo,lang,a.chain,a.compiler)
            else: example(repo,lang)
            files[lang]=snapshot(repo)
        bind=dict(ORANGE_NODE=str(node),ORANGE_PYTHON=str(Path(sys.executable).resolve()),ORANGE_CARGO=str(tools['cargo']),
                  ORANGE_DART=str((tools['flutter'].parent/'cache/dart-sdk/bin/dart').resolve(strict=True)))
        if 'typescript' in languages:
            bind['ORANGE_TYPESCRIPT_DIR']=str(prepare(folder/'toolchain'))
        if a.desktop:
            env.update(bind,OA_LANGUAGE_COMPILER='1' if a.compiler else '0',OA_LANGUAGE_CHAIN='1' if a.chain else '0',OA_LANGUAGE_COUPLED='1' if a.coupled else '0',OA_LANGUAGE_ROOT=name,OA_LANGUAGE_RUNNER=str(exe),OA_LANGUAGE_BRIDGE=str(ROOT/'target/debug/liborange_desktop_bridge.dylib'))
            subprocess.run([tools['flutter'],'--no-version-check','--suppress-analytics','test','--no-pub',
                            '--reporter','expanded','acceptance/source_patch_panel_test.dart' if a.panel else 'acceptance/script_projects_test.dart'],cwd=APP,env=env,timeout=550,check=True)
        else:
            home=folder/'home'
            home.mkdir()
            for lang,original in files.items():
                repo=folder/lang
                def run(action, *args):
                    r=subprocess.run([exe,action,repo,*args],cwd=folder,env=dict(bind,PATH='/usr/bin:/bin',HOME=str(home)),
                                      capture_output=True,text=True,timeout=200)
                    if r.returncode:
                        print(r.stderr[-1200:])
                        raise RuntimeError(lang+' '+action+' failed')
                    return r.stdout
                output=run('plan')
                verify('recheck passed=2 failed=0' in output and 'failed=2' in output, 'missing actual test evidence')
                added=[line for line in output.splitlines() if line.startswith('+') and not line.startswith('+++')]
                expected={'python':['+    return items * unit'],'typescript':['+  return stock - sold;'],
                          'rust':['+pub fn product(a:i32,b:i32)->i32 { a * b }','+pub fn sum(a:i32,b:i32)->i32 { a + b }']}[lang]
                verify(sorted(added)==sorted(expected) and snapshot(repo)==original, 'unexpected change or early write')
                approval,=re.findall(r'apply digest: ([0-9a-f]{64})',output)
                written=run('apply',approval)
                verify('applied' in written and snapshot(repo)!=original, 'no verified change')
                rollback,=re.findall(r'rollback digest: ([0-9a-f]{64})',written)
                verify('reverted' in run('rollback',rollback),'rollback failed')
                print(f'PROBE {lang} failed=2 repaired=2 rolled_back=true',flush=True)
        for lang,original in files.items():
            verify(snapshot(folder/lang)==original,'fixture changed after rollback')
        print('LANGUAGE_RESTORE all_bytes=true',flush=True)


if __name__=='__main__':
    main()
