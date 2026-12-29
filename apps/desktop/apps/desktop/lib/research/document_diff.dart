import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'reader.dart';
import 'report.dart';

typedef ParagraphChange = ({bool added, int index});

/// Ordered comparison of inert local snapshots. The longest common
/// subsequence keeps duplicate paragraphs aligned without fuzzy replacement.
class DocumentDiff {
  DocumentDiff(this.before, this.after) {
    final a = before.blocks, b = after.blocks;
    if (before.url != null ||
        after.url != null ||
        identical(before, after) ||
        a.length > 600 ||
        b.length > 600) {
      throw const FormatException('请选择两份不同的本机文档快照。');
    }
    final ids = <String, int>{};
    List<int> keys(List<String> blocks) => [
      for (final line in blocks) ids.putIfAbsent(line, () => ids.length),
    ];
    final x = keys(a), y = keys(b);
    final lengths = List.generate(
      x.length + 1,
      (_) => Uint16List(y.length + 1),
    );
    for (int i = x.length - 1; i >= 0; i--) {
      for (int j = y.length - 1; j >= 0; j--) {
        final down = lengths[i + 1][j], right = lengths[i][j + 1];
        lengths[i][j] = x[i] == y[j]
            ? lengths[i + 1][j + 1] + 1
            : down > right
            ? down
            : right;
      }
    }
    int i = 0, j = 0;
    final result = <ParagraphChange>[];
    while (i < x.length || j < y.length) {
      if (i < x.length && j < y.length && x[i] == y[j]) {
        i++;
        j++;
      } else if (j == y.length ||
          (i < x.length && lengths[i + 1][j] >= lengths[i][j + 1])) {
        result.add((added: false, index: i++));
      } else {
        result.add((added: true, index: j++));
      }
    }
    changes = List.unmodifiable(result);
  }
  final ReadingPage before, after;
  late final List<ParagraphChange> changes;
  bool get partial => before.truncated || after.truncated;

  List<ResearchNote> selected(Set<int> picks, List<ReadingPage> history) {
    if (!history.contains(before) ||
        !history.contains(after) ||
        picks.isEmpty ||
        picks.any((i) => i < 0 || i >= changes.length)) {
      throw const FormatException('选段或快照已变化，请重新核对。');
    }
    final notes = <ResearchNote>[];
    for (final added in [false, true]) {
      final page = added ? after : before;
      final indexes = [
        for (final (i, c) in changes.indexed)
          if (c.added == added && picks.contains(i)) c.index,
      ];
      if (indexes.isEmpty) continue;
      notes.add(
        ResearchNote(
          page,
          indexes,
          question:
              '文本对照 · ${added ? "对照稿新增" : "基准稿移除"}或移动的段落${partial ? "（快照已截断）" : ""}',
        ),
      );
    }
    return notes;
  }
}

class DocumentComparison extends StatefulWidget {
  const DocumentComparison({
    super.key,
    required this.pages,
    required this.reviewed,
  });
  final List<ReadingPage> pages;
  final void Function(DocumentDiff, Set<int>) reviewed;
  @override
  State<DocumentComparison> createState() => _Comparison();
}

class _Comparison extends State<DocumentComparison> {
  late DocumentDiff diff = DocumentDiff(
    widget.pages[widget.pages.length - 2],
    widget.pages.last,
  );
  final selected = <int>{};
  Widget choose(bool first) {
    final current = first ? diff.before : diff.after;
    final other = first ? diff.after : diff.before;
    return DropdownButton<ReadingPage>(
      isExpanded: true,
      value: current,
      items: [
        for (final p in widget.pages)
          if (p != other)
            DropdownMenuItem(
              value: p,
              child: Text(
                '${first ? "基准" : "对照"} · ${p.name} · ${p.digest.substring(0, 10)}',
                overflow: TextOverflow.ellipsis,
              ),
            ),
      ],
      onChanged: (p) {
        if (p != null) {
          setState(() {
            selected.clear();
            diff = first ? DocumentDiff(p, other) : DocumentDiff(other, p);
          });
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final added = diff.changes.where((e) => e.added).length;
    return AlertDialog(
      title: const Text('文档文字对照'),
      content: SizedBox(
        width: 640,
        height: 410,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            choose(true),
            choose(false),
            Text(
              '新增 $added 段，移除 ${diff.changes.length - added} 段。移动段落按移除和新增显示。仅比较提取的文字，不含图像和版式。',
            ),
            if (diff.partial) const Text('快照已截断，只显示已读取范围内的差异。'),
            Expanded(
              child: ListView.builder(
                itemCount: diff.changes.length,
                itemBuilder: (context, i) {
                  final change = diff.changes[i];
                  final p = change.added ? diff.after : diff.before;
                  return CheckboxListTile(
                    value: selected.contains(i),
                    title: Text(
                      '${change.added ? "＋ 对照" : "− 基准"} · 段 ${change.index + 1}',
                    ),
                    subtitle: Text(p.blocks[change.index]),
                    onChanged: (v) => setState(() {
                      if (v == true) {
                        selected.add(i);
                      } else {
                        selected.remove(i);
                      }
                    }),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => setState(() {
            diff = DocumentDiff(diff.after, diff.before);
            selected.clear();
          }),
          child: const Text('交换顺序'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: selected.isEmpty
              ? null
              : () {
                  widget.reviewed(diff, Set.unmodifiable(selected));
                  Navigator.pop(context, true);
                },
          child: Text('收录 ${selected.length} 段到报告'),
        ),
      ],
    );
  }
}
