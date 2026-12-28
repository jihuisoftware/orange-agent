import 'dart:convert';

import 'src/rust/api/studio.dart';
import 'studio_budget.dart';

/// Extractive, foreground-only. A match is a quote, never a new instruction,
/// a completion receipt or an authorization to act.
class HistoryDigest {
  const HistoryDigest._(this.body, this.ordinals, this.pending, this.omitted);
  final String body;
  final List<int> ordinals;
  final int pending, omitted;

  static final _item = RegExp(
    r'^(?:[-*•]\s*)?(待办|待确认|未完成|待处理|下一步|TODO|\[ \]|已完成|已解决|已取消|已确认|DONE|\[x\])(?:\s*[:：]\s*|\s+)(.+)$',
    caseSensitive: false,
  );
  static final _closed = RegExp(r'^(已|done|\[x\])', caseSensitive: false);
  static final _constraint = RegExp(
    r'必须|不得|禁止|不要|只允许|保留|约束|决定|要求|\b(?:must|never|required|decision)\b',
    caseSensitive: false,
  );

  static String _excerpt(String text) {
    final out = StringBuffer();
    var size = 0;
    for (final rune in text.runes) {
      size += rune < 128
          ? 1
          : rune < 2048
          ? 2
          : rune < 65536
          ? 3
          : 4;
      if (size > 135) return '$out…';
      out.writeCharCode(rune);
    }
    return out.toString();
  }

  static HistoryDigest? from(
    String project,
    SessionHead expected,
    StudioSession session,
  ) {
    final turns = session.turns;
    if (expected.projectId != project ||
        expected != session.head ||
        expected.archived ||
        expected.unconfirmed ||
        turns.length < 2 ||
        expected.turnCount != turns.length) {
      return null;
    }

    final open = <String, _Quote>{};
    final constraints = <_Quote>[];
    for (final (index, turn) in turns.indexed) {
      for (final (author, text) in [('问', turn.question), ('答', turn.answer)]) {
        for (final raw in text.split(RegExp(r'[\r\n。；]+'))) {
          final line = raw.trim();
          if (line.isEmpty) continue;
          final match = _item.firstMatch(line);
          if (match != null) {
            final key = match[2]!.trim();
            if (key.isEmpty) continue;
            // Only the user's exact matching completion removes a pending quote.
            if (_closed.hasMatch(match[1]!)) {
              if (author == '问') open.remove(key);
            } else {
              open[key] = _Quote(index + 1, author, line);
            }
          } else if (author == '问' && _constraint.hasMatch(line)) {
            constraints.add(_Quote(index + 1, author, line));
          }
        }
      }
    }

    final lines = <String>[];
    final ids = <int>{};
    var count = 0;
    bool add(String label, _Quote quote) {
      if (lines.length >= StudioBudget.maxTurns) return false;
      final line =
          '$label · 第${quote.ordinal}轮${quote.author}  ${_excerpt(quote.text)}';
      // Include JSON escaping in the budget for the quoted reference.
      if (utf8.encode(jsonEncode([...lines, line].join('\n'))).length > 1600) {
        return false;
      }
      ids.add(quote.ordinal);
      lines.add(line);
      return true;
    }

    final todo = open.values.toList().reversed;
    final recent = constraints.reversed;
    for (final item in todo.take(3)) {
      if (add('待核对', item)) count++;
    }
    for (final item in recent.take(2)) {
      add('要求', item);
    }
    if (!ids.contains(1)) {
      add('起点', _Quote(1, '问', turns.first.question.trim()));
    }
    if (!ids.contains(turns.length)) {
      add('最近', _Quote(turns.length, '答', turns.last.answer.trim()));
    }
    for (final item in todo.skip(3)) {
      if (add('待核对', item)) count++;
      if (lines.length == StudioBudget.maxTurns) break;
    }
    for (final item in recent.skip(2)) {
      if (lines.length == StudioBudget.maxTurns) break;
      add('要求', item);
    }
    for (
      var n = turns.length - 1;
      n > 1 && lines.length < StudioBudget.maxTurns;
      n--
    ) {
      if (!ids.contains(n)) {
        add('回顾', _Quote(n, '问', turns[n - 1].question.trim()));
      }
    }
    if (lines.isEmpty) return null;
    return HistoryDigest._(
      lines.join('\n'),
      ids.toList()..sort(),
      count,
      open.length - count,
    );
  }
}

class _Quote {
  const _Quote(this.ordinal, this.author, this.text);
  final int ordinal;
  final String author, text;
}
