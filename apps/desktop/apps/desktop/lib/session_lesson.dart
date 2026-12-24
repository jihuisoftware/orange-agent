import 'dart:convert';

import 'src/rust/api/studio.dart';

/// A proposed excerpt, not an assertion that the model's answer was correct.
/// An authorized personal memory editor must still review and confirm a copy.
class SessionLesson {
  const SessionLesson(this.question, this.excerpt, this.ordinal);
  final String question, excerpt;
  final int ordinal;

  static final _sensitive = RegExp(
    r'-----BEGIN |密码|口令|密钥|验证码|私钥|password|passphrase|api[_ -]?key|authorization:|bearer\s|secret|private key|access.token|[A-Za-z0-9_+/=-]{32,}|https?://|[\w.+-]+@[\w.-]+\.[a-z]+',
    caseSensitive: false,
  );
  static final _action = RegExp(
    r'建议|运行|应该|需要|必须|避免|不要|先|再|确认|修复|验证|解决|原因|注意|^(?:use|run|check|avoid|keep|ensure|first|always|never|set|verify|when|if)\b',
    caseSensitive: false,
  );

  static SessionLesson? from(StudioSession room, int index) {
    if (room.head.unconfirmed ||
        room.head.archived ||
        index < 0 ||
        index >= room.turns.length) {
      return null;
    }
    final turn = room.turns[index];
    // No export from a paired-device turn or a mixed history chain.
    final inspect = <int>[index];
    final seen = <int>{};
    while (inspect.isNotEmpty) {
      final i = inspect.removeLast();
      if (!seen.add(i)) continue;
      final selection = room.turns[i].usage?.selection;
      if (selection == null ||
          !const {
            'chat_completions',
            'responses',
          }.contains(selection.protocol)) {
        return null;
      }
      for (final ref in selection.ordinals) {
        if (ref < 1 || ref > i) return null;
        inspect.add(ref - 1);
      }
    }
    final question = turn.question.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (question.isEmpty ||
        utf8.encode(question).length > 280 ||
        _sensitive.hasMatch(question) ||
        _sensitive.hasMatch(turn.answer) ||
        turn.answer.contains('```')) {
      return null;
    }
    final units = turn.answer
        .split(RegExp(r'(?<=[。！？])|(?<=[.!?])\s+|\n+'))
        .map((s) => s.trim())
        .where((s) => s.length >= 6)
        .toList();
    if (units.isEmpty) return null;
    final tokens = RegExp(
      r'[a-z0-9_]{3,}|[一-鿿]{2}',
      caseSensitive: false,
    ).allMatches(question.toLowerCase()).map((m) => m[0]!).toSet();
    final scores = <int, int>{};
    for (final (i, line) in units.indexed) {
      if (utf8.encode(line).length > 720) continue;
      final lower = line.toLowerCase();
      final score =
          (_action.hasMatch(line) ? 5 : 0) +
          tokens.where(lower.contains).length;
      if (score > 0) scores[i] = score;
    }
    final ranked = scores.keys.toList()
      ..sort((a, b) {
        final cmp = scores[b]!.compareTo(scores[a]!);
        return cmp == 0 ? a.compareTo(b) : cmp;
      });
    if (ranked.isEmpty) return null;
    final chosen = <int>[];
    var left = 720;
    for (final i in ranked) {
      final cost = utf8.encode(units[i]).length + 1;
      if (cost > left || chosen.any((n) => units[n] == units[i])) continue;
      chosen.add(i);
      left -= cost;
      if (chosen.length == 3) break;
    }
    if (chosen.isEmpty) return null;
    chosen.sort();
    return SessionLesson(
      question,
      chosen.map((i) => units[i]).join('\n'),
      index + 1,
    );
  }
}
