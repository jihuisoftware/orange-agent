import 'memory_fact.dart';
import 'src/rust/api/studio.dart';
import 'studio_routing.dart' show ModelNeed;

/// Only ranks original turn numbers. No generated text or derived prompt is
/// persisted. This selector is never applied to a device or manual selection.
abstract final class HistoryFocus {
  static final _tokens = RegExp(r'[a-z0-9_]{3,}|[\u3400-\u9fff]+');
  static final _changed = RegExp(
    r'撤销|撤回|作废|取消|忘记|不再|不要记|已完成|已解决|discard|forget|cancel',
    caseSensitive: false,
  );

  static Set<String> terms(String text) {
    final result = <String>{};
    for (final m in _tokens.allMatches(text.toLowerCase())) {
      final s = m[0]!;
      if (s.codeUnitAt(0) < 128) {
        result.add(s);
      } else {
        for (int i = 1; i < s.length && result.length < 48; i++) {
          result.add(s.substring(i - 1, i + 1));
        }
      }
      if (result.length >= 48) break;
    }
    return result;
  }

  static List<int> rank(
    List<StudioTurn> turns,
    String question,
    Set<int> fixed,
  ) {
    if (_changed.hasMatch(question)) return const [];
    final query = terms(question);
    final seen = <String>{
      for (final fact in MemoryFact.suggest(question))
        if (fact.bucket != null) fact.bucket!,
    };
    final candidates = <(int, int)>[];
    for (int i = turns.length; i > 0 && i > turns.length - 48; i--) {
      final item = turns[i - 1];
      final source = item.usage?.selection.protocol;
      if (!const {'chat_completions', 'responses'}.contains(source) ||
          _changed.hasMatch(item.question)) {
        break;
      }
      final facts = MemoryFact.suggest(item.question);
      if (facts.isEmpty) continue;
      final keys = facts.map((f) => f.bucket).whereType<String>().toSet();
      final superseded = keys.any(seen.contains);
      seen.addAll(keys);
      if (fixed.contains(i) || superseded || keys.length != facts.length) {
        continue;
      }
      if (ModelNeed.restrictedHistory(turns, [i], requireLocalOrigin: true)) {
        continue;
      }
      final overlap = terms(item.question).intersection(query).length;
      final priority = facts.any((f) => f.kind == 'constraint')
          ? 3
          : facts.any((f) => f.kind == 'decision')
          ? 2
          : 1;
      candidates.add((i, 4 * overlap + priority));
    }
    candidates.sort(
      (a, b) => b.$2 != a.$2 ? b.$2.compareTo(a.$2) : b.$1.compareTo(a.$1),
    );
    return candidates.map((c) => c.$1).toList(growable: false);
  }
}
