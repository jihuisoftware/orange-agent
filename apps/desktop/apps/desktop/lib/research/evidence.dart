part of 'report.dart';

// Compare only short, explicitly labelled, literal measurements. Do not
// infer units, round numbers, or treat generated answers as source evidence.
final _measurement = RegExp(
  r'^([\u3400-\u9fffA-Za-z][\u3400-\u9fffA-Za-z0-9 ()（）_/-]{0,47}?)'
  r'(?:\s*[:：=]\s*|为\s*|\s+is\s+|\s+)'
  r'([+-]?\d{1,22}(?:\.\d{1,12})?)\s*'
  r'(%|％|元|万元|亿元|美元|万美元|人|次|天|小时|分钟|秒|毫秒|个|件|千克|米|USD|CNY|GB|MB|GiB|MiB|ms|kg|km|kWh)?[。.]?$',
);

String _decimal(String raw) {
  final parts = raw.split('.');
  final integral = BigInt.parse(parts.first).abs();
  final fraction = parts.length == 2
      ? parts[1].replaceFirst(RegExp(r'0+$'), '')
      : '';
  final sign =
      raw.startsWith('-') && (integral != BigInt.zero || fraction.isNotEmpty)
      ? '-'
      : '';
  return '$sign$integral${fraction.isEmpty ? "" : ".$fraction"}';
}

typedef _Observation = ({String value, String unit, int source, int paragraph});

class ResearchCitation {
  const ResearchCitation._(this.note, this.paragraph, this.label);
  final ResearchNote note;
  final int paragraph;
  final String label;
}

typedef ResearchFinding = ({
  int priority,
  String title,
  List<ResearchCitation> citations,
  int count,
});

List<ResearchFinding> _findings(List<ResearchNote> notes) {
  final groups = <String, List<_Observation>>{};
  final seen = <(String, int)>{};
  for (final (i, note) in notes.indexed) {
    for (final entry in note._segments.entries) {
      if (!seen.add((note.digest, entry.key))) continue;
      for (final sentence in entry.value.split(RegExp(r'[。；;\n]'))) {
        if (sentence.length > 128) continue;
        final match = _measurement.firstMatch(sentence.trim());
        if (match == null) continue;
        final label = match[1]!.trim().replaceAll(RegExp(r'\s+'), ' ');
        final unit = (match[3] ?? '').replaceAll('％', '%');
        (groups[label] ??= []).add((
          value: _decimal(match[2]!),
          unit: unit,
          source: i,
          paragraph: entry.key,
        ));
      }
    }
  }
  final checks = <ResearchFinding>[];
  for (final entry in groups.entries) {
    final rows = entry.value;
    final docs = rows.map((r) => notes[r.source].digest).toSet();
    final sameUnit = rows.map((r) => r.unit).toSet().length == 1;
    final differs = rows.map((r) => r.value).toSet().length > 1;
    final origins = rows.map((r) {
      final note = notes[r.source];
      return Uri.tryParse(note.source)?.host.isNotEmpty == true
          ? Uri.parse(note.source).host
          : note.name;
    }).toSet();
    final (priority, status) = !sameUnit
        ? (1, '单位不同或缺失，不能直接比较')
        : differs
        ? (0, '数值有分歧，请核对口径和日期')
        : docs.length < 2 || origins.length < 2
        ? (3, '证据不足，仅一份内容或同一来源')
        : (2, '不同来源数值一致');
    final refs = rows
        .take(6)
        .map(
          (r) => ResearchCitation._(
            notes[r.source],
            r.paragraph,
            '${r.value}${r.unit} [资料 ${r.source + 1} · 段 ${r.paragraph + 1}]',
          ),
        );
    checks.add((
      priority: priority,
      title: '${entry.key} · $status',
      citations: List<ResearchCitation>.unmodifiable(refs),
      count: rows.length,
    ));
  }
  checks.sort(
    (a, b) => a.priority != b.priority
        ? a.priority.compareTo(b.priority)
        : a.title.compareTo(b.title),
  );
  return checks;
}

String _crossCheck(List<ResearchNote> notes) {
  if (notes.isEmpty) return '';
  final checks = _findings(notes);
  if (checks.isEmpty) {
    return '证据不足，所选原文中没有可直接核对的带名称数值。';
  }

  return [
    '仅比较所选原文的同名指标，未确认各来源独立性、时间和统计口径。',
    for (final check in checks.take(12))
      '${check.title}\n${check.citations.map((c) => c.label).join("  ")}${check.count > 6 ? " 等 ${check.count} 处" : ""}',
    if (checks.length > 12) '另有 ${checks.length - 12} 项未列出，请缩小选段范围。',
  ].join('\n');
}
