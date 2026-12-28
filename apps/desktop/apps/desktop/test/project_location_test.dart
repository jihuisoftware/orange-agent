import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_location.dart';

void main() {
  test('only matching compiler output from known relative paths can suggest a file', () {
    const first = 'src/item.ts';
    const second = 'src/tax.ts';
    const header = 'typescript compilation failed';
    const row = 'src/item.ts:12:4: TS2322 Type mismatch';
    final hits = compilerHints(
      'typescript',
      '$header\n$row\n$row\nsrc/tax.ts:3:1: TS2304 Unknown identifier',
      [first, second],
    );
    expect(hits.keys, [first, second]);
    expect(hits[first]!.single.line, 12);
    expect(hits[first]!.single.column, 4);
    for (final path in [
      '../src/item.ts',
      '/src/item.ts',
      'src/../item.ts',
      'src/.keys.ts',
      'src/item.py',
    ]) {
      expect(
        compilerHints(
          'typescript',
          '$header\n${row.replaceFirst(first, path)}',
          [path],
        ),
        isEmpty,
      );
    }
    expect(compilerHints('typescript', '$header\n$row', [second]), isEmpty);
    expect(compilerHints('typescript', 'tests failed\n$row', [first]), isEmpty);
    expect(
      compilerHints(
        'typescript',
        '$header\n${row.replaceFirst("TS2322", "SyntaxError")}',
        [first],
      ),
      isEmpty,
    );
  });
  test('Rust unit assertions stay within the failed harness and module', () {
    const path = 'core/src/input/units/mod.rs';
    const target = 'core/src/lib.rs';
    const log = """     Running unittests core/src/lib.rs
test input::units::tests::pasted ... FAILED
thread 'input::units::tests::pasted' (53) panicked at core/src/input/units/mod.rs:21:5:
assertion `left == right` failed
  left: None
 right: Some(4)""";
    final rows = projectAssertions(log, [target, path]);
    expect(rows.single.name, 'input::units::tests::pasted');
    expect(rows.single.line, 21);
    expect(projectAssertions(log, [path]), isEmpty);
    for (final invalid in [
      log.replaceFirst('... FAILED', '... ok'),
      log.replaceFirst(target, 'other/src/lib.rs'),
      log.replaceFirst("thread 'input", "thread 'copy"),
      log.replaceFirst("thread '", "Running tests/other.rs\nthread '"),
    ]) {
      expect(
        projectAssertions(invalid, [target, path, 'other/src/lib.rs']),
        isEmpty,
      );
    }
  });
  test('Dart assertion navigation requires an in-scope test and the reported argument column', () {
    const p = 'test/scale_test.dart';
    const log =
        "'file://<project>/$p': Failed assertion: line 7 pos 10: 'scale(3)==2': is not true.";
    final hit = projectAssertions(log, [p]).single;
    expect((hit.path, hit.line, hit.column), (p, 7, 10));
    expect(
      assertionSource(hit, '  assert(scale(3)==2);')!.symbols,
      contains('scale'),
    );
    expect(assertionSource(hit, ' assert(scale(3)==2);'), isNull);
    expect(assertionSource(hit, '//assert(scale(3)==2);'), isNull);
    expect(projectAssertions(log, []), isEmpty);
    for (final alt in [
      'lib/scale_test.dart',
      'test/../scale_test.dart',
      'test/.private_test.dart',
    ]) {
      expect(projectAssertions(log.replaceFirst(p, alt), [alt]), isEmpty);
    }
  });
  test('assertion hints require an authorized test and matching column', () {
    String message(String name) =>
        "thread 'names::edge' (209) panicked at $name:23:5:\nassertion `left == right` failed\n  left: 9\n right: 3";
    const path = 'crates/parser/tests/read.rs';
    final line = message(path);
    expect(projectAssertions(line, []), isEmpty);
    for (final invalid in [
      'src/read.rs',
      'tests/../src/read.rs',
      '/tests/read.rs',
      'tests/.secret.rs',
    ]) {
      expect(projectAssertions(message(invalid), [invalid]), isEmpty);
    }
    final item = projectAssertions('$line\n$line', [path]).single;
    expect(
      (item.name, item.path, item.line, item.column),
      ('names::edge', path, 23, 5),
    );
    final at = assertionSource(item, '    assert_eq!(parser::score(a,b),3);')!;
    expect(at.symbols, contains('score'));
    expect(assertionSource(item, '//  assert_eq!(mistake(),3);'), isNull);
    expect(
      assertionSource(item, '   assert_eq!(parser::score(a,b),3);'),
      isNull,
    );
    expect(assertionSource(item, '    panic!();'), isNull);
  });
  const file = 'src/status.rs';
  const patch = '''diff --git a/old/src/status.rs b/new/src/status.rs
--- a/old/src/status.rs
+++ b/new/src/status.rs
@@ -5,2 +5,3 @@ fn status()
 context
-    crate::Long(self).read()
+    Short(self).read()
+    // x
@@ -10 +11 @@
---raw
+++raw
''';
  test(
    'pick current side, retain exact lines and deduplicate local pivots',
    () {
      final before = projectLocations(
        patch,
        file,
        applied: false,
        targets: ['status', 'status', '../bad'],
      );
      final after = projectLocations(patch, file, applied: true, targets: []);
      expect(before.map((v) => v.line), [6, 10]);
      expect(after.map((v) => v.line), [6, 11]);
      expect(before.first.text, '    crate::Long(self).read()');
      expect(before.first.symbols, ['status', 'Long', 'read', 'Short']);
      expect(after.last.text, '++raw');
    },
  );
  test('insertion and deletion use the exact available adjacent row', () {
    const added = '''diff --git a/old/src/status.rs b/new/src/status.rs
@@ -7,2 +7,3 @@
 fn check(){
+    prepare();
     run();''';
    final before = projectLocations(
      added,
      file,
      applied: false,
      targets: [],
    ).single;
    expect((before.line, before.text), (7, 'fn check(){'));
    final applied = projectLocations(
      added,
      file,
      applied: true,
      targets: [],
    ).single;
    expect((applied.line, applied.text), (8, '    prepare();'));
    final removed = added
        .replaceFirst('-7,2 +7,3', '-7,3 +7,2')
        .replaceFirst('+    prepare', '-    prepare');
    final after = projectLocations(
      removed,
      file,
      applied: true,
      targets: [],
    ).single;
    expect((after.line, after.text), (7, 'fn check(){'));
    const created = '''diff --git a/new/src/status.rs b/new/src/status.rs
@@ -0,0 +1 @@
+pub fn entry(){}''';
    expect(
      projectLocations(created, file, applied: false, targets: []),
      isEmpty,
    );
  });
  test('never infer positions for mismatched or incomplete snapshots', () {
    expect(
      projectLocations(patch, 'other', applied: false, targets: []),
      isEmpty,
    );
    expect(
      projectLocations(
        patch.replaceFirst('+11 @@', '+11,4 @@'),
        file,
        applied: true,
        targets: [],
      ),
      isEmpty,
    );
    expect(
      projectLocations(
        patch.replaceFirst('-5,2', '-5,5'),
        file,
        applied: false,
        targets: [],
      ),
      isEmpty,
    );
  });
}
