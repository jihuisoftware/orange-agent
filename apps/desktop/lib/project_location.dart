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
