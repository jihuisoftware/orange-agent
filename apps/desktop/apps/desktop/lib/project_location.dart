/// A review pivot from Orange-Project's two-snapshot Git diff. Never used
/// for applying a patch, granting access, or marking a file as reviewed.
typedef ProjectLocation = ({
  String path,
  int line,
  String text,
  List<String> symbols,
});

final _hunk = RegExp(r'^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@');
final _identifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,127}$');
final _reference = RegExp(r'\b([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(|::)');

/// Prefer a changed line on the current side. For a pure insertion or deletion
/// use an exact adjacent context line if that side contains no changed row.
/// Never guess a line for an absent file or a hunk without context.
List<ProjectLocation> projectLocations(
  String part,
  String path, {
  required bool applied,
  required Iterable<String> targets,
}) {
  final rows = part.split('\n');
  if (rows.first != 'diff --git a/old/$path b/new/$path' &&
      rows.first != 'diff --git a/new/$path b/new/$path') {
    return [];
  }
  final out = <ProjectLocation>[];
  for (var i = 1; i < rows.length; i++) {
    final header = _hunk.firstMatch(rows[i]);
    if (header == null) continue;
    int number(int field) => int.tryParse(header.group(field) ?? '1') ?? -1;
    var old = number(1), fresh = number(3);
    var left = number(2), right = number(4);
    if ([old, fresh, left, right].any((v) => v < 0 || v > 0x7fffffff)) {
      return [];
    }
    final symbols = targets.where(_identifier.hasMatch).take(6).toSet();
    String? text;
    var line = 0;
    var changed = false;
    ({String text, int line})? adjacent;
    while (left != 0 || right != 0) {
      if (++i >= rows.length || rows[i].isEmpty) return [];
      final row = rows[i];
      if (row == r'\ No newline at end of file') continue;
      final kind = row[0];
      if (![' ', '+', '-'].contains(kind)) return [];
      final content = row.substring(1).replaceFirst(RegExp(r'\r$'), '');
      if (kind != ' ') {
        changed = true;
      } else if ((!changed || adjacent == null) &&
          content.trim().isNotEmpty &&
          content.length <= 400) {
        adjacent = (text: content, line: applied ? fresh : old);
      }
      if (kind != ' ' && symbols.length < 10) {
        for (final ref in _reference.allMatches(content)) {
          final name = ref[1]!;
          if (_identifier.hasMatch(name) &&
              !const {
                'crate',
                'super',
                'self',
                'if',
                'for',
                'while',
                'match',
                'return',
              }.contains(name)) {
            symbols.add(name);
          }
          if (symbols.length >= 10) break;
        }
      }
      if (kind == (applied ? '+' : '-') &&
          text == null &&
          content.trim().isNotEmpty &&
          content.length <= 400) {
        line = applied ? fresh : old;
        text = content;
      }
      if (kind != '+') {
        old++;
        left--;
      }
      if (kind != '-') {
        fresh++;
        right--;
      }
      if (left < 0 || right < 0) return [];
    }
    if (changed && text == null && adjacent != null) {
      text = adjacent.text;
      line = adjacent.line;
    }
    if (text != null && line > 0) {
      out.add((
        path: path,
        line: line,
        text: text,
        symbols: symbols.toList(growable: false),
      ));
    }
  }
  return out;
}

/// A diagnostic is just a navigation hint. Require the path to be present
/// in the current verified report and match the Rust harness when applicable.
typedef AssertionLocation = ({String name, String path, int line, int column});

final _panic = RegExp(
  r"^thread '([A-Za-z0-9_:]{1,160})'(?: \([0-9]+\))? panicked at ([a-zA-Z0-9_./-]{1,220}):([1-9][0-9]{0,5}):([1-9][0-9]{0,4}):$",
);

final _dartFailure = RegExp(
  r"^'file://<project>/(test/[a-zA-Z0-9_./-]{1,210}_test\.dart)': Failed assertion: line ([1-9][0-9]{0,5}) pos ([1-9][0-9]{0,4}): '.+': is not true\.$",
);

// Unit tests may be inside a production file. Bind them to Cargo's
// package-specific harness and the exact failed test, including module path.
bool _unitFailure(
  String? harness,
  String name,
  String path,
  List<String> paths,
  Set<String> failed,
) {
  if (harness == null || !paths.contains(harness) || !failed.contains(name)) {
    return false;
  }
  final root = RegExp(r'^((?:[^/]+/)*src/)(?:lib|main)\.rs$')
      .firstMatch(harness);
  if (root == null || !path.startsWith(root[1]!)) return false;
  if (path == harness) return true;
  final leaf = path
      .substring(root[1]!.length)
      .replaceFirst(RegExp(r'(/mod)?\.rs$'), '');
  return leaf.isNotEmpty && name.startsWith('${leaf.replaceAll('/', '::')}::');
}

List<AssertionLocation> projectAssertions(
  String diagnostics,
  List<String> paths,
) {
  final rows = diagnostics.split('\n');
  final seen = <String>{};
  final assertions = <AssertionLocation>[];
  String? harness;
  final failed = <String>{};
  for (var i = 0; i < rows.length && assertions.length < 12; i++) {
    final row = rows[i].trimLeft();
    if (row.startsWith('Running ')) {
      const prefix = 'Running unittests ';
      harness = row.startsWith(prefix) ? row.substring(prefix.length) : null;
      failed.clear();
    } else if (row.length > 16 &&
        row.startsWith('test ') &&
        row.endsWith(' ... FAILED')) {
      failed.add(row.substring(5, row.length - ' ... FAILED'.length));
    }
    if (_dartFailure.firstMatch(rows[i]) case final dart?) {
      final path = dart[1]!,
          line = int.parse(dart[2]!),
          column = int.parse(dart[3]!);
      if (column >= 8 &&
          paths.contains(path) &&
          !path.split('/').any((s) => s.isEmpty || s.startsWith('.')) &&
          seen.add('$path:$line:$column')) {
        assertions.add((
          name: path.split('/').last,
          path: path,
          line: line,
          column: column,
        ));
      }
      continue;
    }
    if (i + 3 >= rows.length) continue;
    final match = _panic.firstMatch(rows[i]);
    if (match == null ||
        !rows[i + 1].startsWith('assertion `left == right` failed') ||
        !rows[i + 2].trimLeft().startsWith('left: ') ||
        !rows[i + 3].trimLeft().startsWith('right: ')) {
      continue;
    }
    final path = match[2]!,
        line = int.parse(match[3]!),
        column = int.parse(match[4]!);
    final parts = path.split('/');
    if (!paths.contains(path) ||
        !path.endsWith('.rs') ||
        !(parts.contains('tests') ||
            _unitFailure(harness, match[1]!, path, paths, failed)) ||
        parts.any((s) => s.isEmpty || s.startsWith('.')) ||
        !seen.add('$path:$line:$column')) {
      continue;
    }
    assertions.add((name: match[1]!, path: path, line: line, column: column));
  }
  return assertions;
}

ProjectLocation? assertionSource(AssertionLocation failure, String row) {
  if (row.length > 400 || row.contains('\r') || row.contains('\n')) return null;
  final dart = failure.path.endsWith('.dart');
  final marker = dart ? 'assert(' : 'assert_eq!';
  // Dart reports the argument column. Rust reports the macro name.
  final start = failure.column - 1 - (dart ? marker.length : 0);
  if (start < 0 ||
      start >= row.length ||
      row.substring(0, start).trim().isNotEmpty ||
      !row.startsWith(marker, start)) {
    return null;
  }
  final symbols = <String>{};
  for (final match in _reference.allMatches(
    row.substring(start + marker.length),
  )) {
    symbols.add(match[1]!);
    if (symbols.length == 8) break;
  }
  return (
    path: failure.path,
    line: failure.line,
    text: row,
    symbols: symbols.toList(growable: false),
  );
}

/// Navigation hints only. Only the first block printed by the isolated
/// compiler is eligible; ordinary test output is not a file locator.
typedef CompilerHint = ({String code, int line, int column, String detail});

Map<String, List<CompilerHint>> compilerHints(
  String language,
  String diagnostics,
  Iterable<String> candidates,
) {
  final header = switch (language) {
    'dart' => 'dart analysis or compilation failed',
    'rust' => 'cargo compilation or execution failed',
    'typescript' => 'typescript compilation failed',
    'python' => 'python compilation failed',
    _ => null,
  };
  if (header == null || diagnostics.length > 8192) return {};
  final lines = diagnostics.split('\n');
  if (lines.first.trimRight() != header) return {};
  final allowed = candidates.toSet();
  final pattern = RegExp(
    r'^([a-zA-Z0-9_./-]{1,220}):([1-9][0-9]{0,5}):([1-9][0-9]{0,4})(:?) ([A-Za-z0-9_]{1,96}) (.+)$',
  );
  final result = <String, List<CompilerHint>>{};
  for (final raw in lines.skip(1).take(6)) {
    final m = pattern.firstMatch(raw.trimRight());
    if (m == null) break;
    final path = m[1]!, code = m[5]!;
    if (!allowed.contains(path) ||
        path.split('/').any((s) => s.isEmpty || s.startsWith('.'))) {
      continue;
    }
    if ((m[4] == ':') != (language == 'typescript' || language == 'python')) {
      continue;
    }
    final match = switch (language) {
      'typescript' =>
        path.endsWith('.ts') && RegExp(r'^TS[0-9]+$').hasMatch(code),
      'python' => path.endsWith('.py') && code == 'SyntaxError',
      'rust' =>
        path.endsWith('.rs') &&
            (code == 'rustc' || RegExp(r'^E[0-9]{4}$').hasMatch(code)),
      'dart' =>
        path.endsWith('.dart') && RegExp(r'^[a-z0-9_]+$').hasMatch(code),
      _ => false,
    };
    if (!match ||
        RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]')
            .hasMatch(m[6]!)) {
      continue;
    }
    final issue = (
      line: int.parse(m[2]!),
      column: int.parse(m[3]!),
      code: code,
      detail: m[6]!,
    );
    final list = result.putIfAbsent(path, () => []);
    if (!list.contains(issue)) list.add(issue);
  }
  return result;
}
