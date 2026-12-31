import 'dart:convert';

import 'reader.dart';

part 'evidence.dart';

class ResearchNote {
  ResearchNote(
    ReadingPage page,
    List<int> indexes, {
    this.answer,
    this.highlight,
    this.matches = const {},
    this.question,
    this.deviceExpiry,
  }) : name = page.name,
       source = page.url?.toString() ?? '本机文件',
       digest = page.digest,
       paragraphs = List.unmodifiable(indexes.toSet().toList()..sort()),
       evidence = page.extract(indexes),
       _segments = Map.unmodifiable({
         for (final i in indexes) i: page.blocks[i],
       });
  final Map<int, String> _segments;
  final String name, source, digest, evidence;
  final List<int> paragraphs;

  /// No page is kept alive by a note. Only an exact, still-open snapshot
  /// may supply the adjacent paragraphs for a local read-only comparison.
  ReadingPage? match(Iterable<ReadingPage> history) {
    for (final page in history) {
      if (page.digest == digest &&
          page.name == name &&
          (page.url?.toString() ?? '本机文件') == source &&
          paragraphs.every((i) => i >= 0 && i < page.blocks.length) &&
          page.extract(paragraphs) == evidence) {
        return page;
      }
    }
    return null;
  }

  final String? answer, question;
  final String? highlight;
  final Map<int, List<String>> matches;
  final String? deviceExpiry;
  String get origin => deviceExpiry == null ? '本机分析' : '自有设备 · Qwen3.5 9B';
}

class ResearchReport {
  final _items = <ResearchNote>[];
  List<ResearchNote> get items => List.unmodifiable(_items);

  Iterable<ResearchFinding> get findings => _findings(_items).take(12);

  String? resolve(ResearchCitation ref, Iterable<ReadingPage> livePages) {
    if (!_items.contains(ref.note) ||
        !ref.note.paragraphs.contains(ref.paragraph)) {
      return null;
    }
    return ref.note.match(livePages)?.blocks[ref.paragraph];
  }

  void addAll(List<ResearchNote> additions) {
    final edit = ResearchReport().._items.addAll(_items);
    for (final note in additions) {
      edit.add(note);
    }
    _items.addAll(additions);
  }

  void add(ResearchNote item) {
    if (_items.length >= 12) throw const FormatException('一份报告最多收录 12 条摘录。');
    if (_items.any(
      (v) =>
          v.digest == item.digest &&
          v.source == item.source &&
          v.evidence == item.evidence &&
          v.answer == item.answer &&
          v.question == item.question,
    )) {
      throw const FormatException('这份内容已加入报告。');
    }
    if (utf8.encode(_render([..._items, item])).length > 65536) {
      throw const FormatException('报告已超过 64 KiB，请减少选段。');
    }
    _items.add(item);
  }

  void remove(int index) => _items.removeAt(index);
  bool get hasDeviceAnswers => _items.any((item) => item.deviceExpiry != null);
  bool removeExpired({required bool paired, required int nowSeconds}) {
    final count = _items.length;
    _items.removeWhere(
      (item) =>
          item.deviceExpiry != null &&
          (!paired || (int.tryParse(item.deviceExpiry!) ?? 0) <= nowSeconds),
    );
    return count != _items.length;
  }

  void clear() => _items.clear();
  String office() {
    if (_items.isEmpty) throw const FormatException('没有可导出的摘录。');
    final checks = _crossCheck(_items);
    return jsonEncode([
      for (final (i, note) in _items.indexed)
        [
              note.name,
              note.source,
              note.digest,
              note.question ?? '',
              [
                if (i == 0 && checks.isNotEmpty) checks,
                if (note.highlight != null || note.answer != null)
                  note.highlight != null
                      ? '原文要点\n${note.highlight}'
                      : note.answer == null
                      ? ''
                      : '${note.origin}\n${note.answer}',
              ].join('\n\n'),
              note.evidence,
            ]
            .map(
              (v) => v.replaceAll(
                RegExp(
                  r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\u202a-\u202e\u2066-\u2069]',
                ),
                '',
              ),
            )
            .toList(),
    ]);
  }

  String render() => _render(_items);

  // Indent every untrusted line so neither linked images nor embedded HTML
  // from files, pages or answers become active Markdown in the exported file.
  static String _literal(String value) => value
      .replaceAll(
        RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F\x7F\u202a-\u202e\u2066-\u2069]'),
        '',
      )
      .split(RegExp(r'\r\n?|\n'))
      .map((s) => '    $s')
      .join('\n');
  static String _render(List<ResearchNote> notes) {
    final out = StringBuffer(
      '# 资料研究报告\n\n共 ${notes.length} 条摘录，${notes.map((v) => v.digest).toSet().length} 份不同内容。\n',
    );
    final checks = _crossCheck(notes);
    if (checks.isNotEmpty) out.writeln('\n## 交叉核对\n\n${_literal(checks)}');
    if (notes.any((note) => note.highlight != null)) {
      out.writeln('\n## 主题与原文要点\n');
      for (final (i, note) in notes.indexed) {
        if (note.highlight case final excerpt?) {
          out.writeln(_literal('[资料 ${i + 1}] ${note.question}\n$excerpt'));
        }
      }
      out.writeln('\n要点仅摘录所选段落，未核实资料中的主张。');
      // Derive references at render time so removing an excerpt removes its
      // index entries and renumbers the remaining sources.
      final index = <String, Map<String, String>>{};
      for (final (i, note) in notes.indexed) {
        for (final passage in note.matches.entries) {
          for (final word in passage.value) {
            final refs = index[word] ??= {};
            refs.putIfAbsent(
              note.source,
              () => '[资料 ${i + 1} · 段 ${passage.key + 1}]',
            );
          }
        }
      }
      final shared = index.entries.where((e) => e.value.length > 1).take(12);
      if (shared.isNotEmpty) {
        out.writeln('\n## 跨来源检索词对照\n');
        for (final term in shared) {
          out.writeln(_literal('${term.key}  ${term.value.values.join("  ")}'));
        }
      }
    }
    for (final (i, n) in notes.indexed) {
      out.writeln('\n## 资料 ${i + 1}\n');
      out.writeln(_literal('${n.name}\n${n.source}\nSHA-256 ${n.digest}'));
      if (n.question != null) {
        out.writeln('\n### 问题\n\n${_literal(n.question!)}');
      }
      if (n.answer != null) {
        out.writeln('\n### ${n.origin}（推断，待核实）\n\n${_literal(n.answer!)}');
      }
      out.writeln('\n### 原文依据\n\n${_literal(n.evidence)}');
    }
    return out.toString();
  }

  static String index(List<Map> records) {
    if (records.isEmpty || records.length > 8) {
      throw const FormatException('请选择 1 至 8 份资料。');
    }
    final sorted = [...records]
      ..sort(
        (a, b) => '${a["extension"]}:${a["name"]}'.compareTo(
          '${b["extension"]}:${b["name"]}',
        ),
      );
    final seen = <String, int>{};
    final out = StringBuffer();
    for (final (i, row) in sorted.indexed) {
      final digest = row['sha256'] as String;
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
        throw const FormatException('资料摘要无效。');
      }
      out.writeln('\n## 文件 ${i + 1}\n');
      out.writeln(
        _literal('${row["name"]}\n${row["extension"]} · SHA-256 $digest'),
      );
      if (seen.containsKey(digest)) {
        out.writeln('\n与文件 ${seen[digest]} 内容相同，未重复提取。');
        continue;
      }
      seen[digest] = i + 1;
      final text = row['text'] as String;
      final lines = const LineSplitter().convert(text);
      final headings = lines.where(
        (s) =>
            RegExp(r'^\s*(?:#{1,6} |[-*] \[[ xX]\] |第 [0-9]+ 页)').hasMatch(s),
      );
      final brief =
          (headings.isEmpty
                  ? lines.where((s) => s.trim().isNotEmpty).take(2)
                  : headings.take(10))
              .map((s) => String.fromCharCodes(s.runes.take(120)));
      out.writeln('\n${_literal(brief.join("\n"))}');
    }
    final index =
        '# 本机文件索引\n\n${sorted.length} 个文件，${seen.length} 份不同内容。\n$out';
    if (utf8.encode(index).length > 65536) {
      throw const FormatException('索引过大，请分批处理。');
    }
    return index;
  }
}
