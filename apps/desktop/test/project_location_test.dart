import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_location.dart';

void main() {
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
