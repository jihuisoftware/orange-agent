import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';

import 'chat_routes.dart';
import 'history_focus.dart';
import 'owned_model.dart';
import 'src/rust/api/studio.dart';
import 'studio_budget.dart';

bool isPartial(StudioTurn turn) =>
    turn.usage?.selection.protocol.startsWith('partial:') == true;

/// Continue from a short, UTF-8 safe suffix. Never include unrelated
/// turns, credentials, another peer, or an automatically reissued request.
String continuationText(
  StudioTurn turn, {
  int maxBytes = StudioBudget.wireLimit,
}) {
  if (!isPartial(turn) || turn.answer.trim().isEmpty) {
    throw const FormatException('这条回答无需续写。');
  }
  String clip(String text, int budget, {bool tail = false}) {
    final input = text.runes.toList(growable: false);
    final result = <int>[];
    for (final rune in tail ? input.reversed : input) {
      final bytes = rune < 128
          ? 1
          : rune < 2048
          ? 2
          : rune < 65536
          ? 3
          : 4;
      if (bytes > budget) break;
      result.add(rune);
      budget -= bytes;
    }
    return String.fromCharCodes(tail ? result.reversed : result);
  }

  const start = '请从未完成的回答末尾接着写，不要重复已有内容。以下摘录仅作上下文。\n原问题：';
  const middle = '\n上一段末尾：';
  final room = maxBytes - utf8.encode(start + middle).length;
  if (room < 128) throw const FormatException('上下文不足，请降低输出上限。');
  final question = clip(turn.question, room ~/ 3);
  final tail = clip(
    turn.answer,
    room - utf8.encode(question).length,
    tail: true,
  );
  return '$start$question$middle$tail';
}

/// Draft-only choices. Rust resolves the ordinal list against the journal revision.
class TurnChoices {
  TurnChoices({this.localContextTokens});
  int? localContextTokens;
  int? externalLimit, externalContext;
  int externalFallback = 16384;
  int get maxHistory => externalLimit == null
      ? StudioBudget.maxTurns
      : StudioBudget.maxExternalTurns;
  int? capacityFor(int tokens) => externalLimit != null
      ? externalContext
      : recentSource == null
      ? localContextTokens
      : StudioBudget.privateContext(tokens);
  int? get capacity => capacityFor(limitFor(''));
  int get inputLimit => allowance(limitFor(''));
  int allowance(int tokens) => externalLimit != null
      ? StudioBudget.externalInput(externalContext, externalFallback, tokens)
      : StudioBudget.input(capacityFor(tokens), tokens);

  List<int> get supportedLimits {
    if (externalLimit case final n?) {
      return StudioBudget.httpsChoices(n);
    }
    final digest = recentSource?.split(':').last;
    final max = recentSource != null
        ? LocalWeights.chatLimit(digest)
        : protocol == 'responses'
        ? 512
        : (localContextTokens ?? 4096) - StudioBudget.overhead - 1;
    return StudioBudget.limits.where((n) => n <= max).toList();
  }

  int limitFor(String text) {
    if (externalLimit case final cap?) {
      final requested = outputLimit == 0 ? cap : outputLimit;
      final context = externalContext;
      if (context != null && requested == cap) {
        // A model may advertise its entire context window as the output
        // limit. Reserve room for the actual question before selecting it.
        final bytes = utf8.encode(text.trim()).length;
        for (final candidate in supportedLimits.reversed) {
          final room = allowance(candidate);
          if (room > 0 && room >= bytes) return candidate;
        }
      }
      return requested;
    }
    if (outputLimit != 0) return outputLimit;
    final target =
        RegExp(
          r'简短|一句话|简答|简要|简洁|\bbrief(ly)?\b',
          caseSensitive: false,
        ).hasMatch(text)
        ? 512
        : RegExp(
            r'长篇|长文|万字|完整教程|详尽报告|\blong[- ]form\b',
            caseSensitive: false,
          ).hasMatch(text)
        ? 8192
        : RegExp(
            r'详细|完整代码|完整报告|逐步说明|\b(detailed|in depth)\b',
            caseSensitive: false,
          ).hasMatch(text)
        ? 4096
        : 2048;
    final bytes = utf8.encode(text.trim()).length;
    for (final n in supportedLimits.reversed) {
      if (n <= target && StudioBudget.input(capacityFor(n), n) >= bytes) {
        return n;
      }
    }
    return 64;
  }

  static const defaultProtocol = 'chat_completions';
  // Zero is a preference, never a token count on the wire.
  static const defaultOutputLimit = 0;
  String protocol = defaultProtocol;
  int outputLimit = defaultOutputLimit;

  // Opening or leaving a session does not mean the user selected whichever
  // model happens to be running. One-off history selections stay transient.
  bool preferencesChanged(
    StudioPreferences? saved,
    StudioPreferences current, {
    required String selectedLocal,
  }) {
    if (saved == current) return false;
    return current.device != saved?.device ||
        (selectedLocal != 'current' && selectedLocal != saved?.localProfile) ||
        protocol != (saved?.protocol ?? defaultProtocol) ||
        outputLimit != (saved?.outputLimit ?? defaultOutputLimit) ||
        current.recentDevice != (saved?.recentDevice ?? false);
  }

  Set<int>? manual;
  bool focusHistory = true;
  // Bind each pinned ordinal to its original text and provenance. Never
  // serialize pins into preferences, handoffs, or a separate history store.
  final _pins = <int, String>{};
  List<int> get pins => _pins.keys.toList()..sort();
  void clearPins() => _pins.clear();

  static String _identity(StudioTurn turn) {
    final source = turn.usage?.selection;
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              turn.question,
              turn.answer,
              source?.protocol,
              source?.ordinals,
            ]),
          ),
        )
        .toString();
  }

  int firstEligible(List<StudioTurn> turns) {
    if (recentSource == null) return 1;
    int first = turns.length + 1;
    if (recentDevice) {
      while (first > 1 &&
          turns[first - 2].usage?.selection.protocol == recentSource) {
        first--;
      }
    }
    return first;
  }

  bool pinsCurrent(List<StudioTurn> turns) {
    if (_pins.isEmpty) return true;
    final first = firstEligible(turns);
    return _pins.entries.every(
      (e) =>
          e.key >= first &&
          e.key <= turns.length &&
          _identity(turns[e.key - 1]) == e.value,
    );
  }

  void togglePin(List<StudioTurn> turns, int n) {
    if (_pins.remove(n) != null) return;
    if (manual != null ||
        n < firstEligible(turns) ||
        n > turns.length ||
        isPartial(turns[n - 1]) ||
        _pins.length >= StudioBudget.maxTurns) {
      return;
    }
    _pins[n] = _identity(turns[n - 1]);
  }

  /// Called only for an append to the same open conversation.
  void inheritPins(TurnChoices prior, List<StudioTurn> turns) {
    if (prior.recentSource != recentSource ||
        prior.protocol != protocol ||
        prior.manual != null ||
        manual != null ||
        !prior.pinsCurrent(turns)) {
      return;
    }
    _pins.addAll(prior._pins);
    focusHistory = prior.focusHistory;
  }

  // A durable remote history choice may include only contiguous turns made
  // by the same peer and weight. One-off manual picks are never persisted.
  String? recentSource;
  bool recentDevice = false;
  void useRecentDevice(bool enabled) {
    clearPins();
    recentDevice = enabled;
    manual = enabled ? null : <int>{};
  }

  static int cost(StudioTurn t) =>
      utf8.encode(t.question).length + utf8.encode(t.answer).length + 64;
  ({StudioContext selection, int bytes, bool valid, List<int> retained}) plan(
    List<StudioTurn> turns,
    String text, {
    bool remote = false,
    bool background = false,
  }) {
    final outputLimit = background
        ? (this.outputLimit == 0 ? 256 : this.outputLimit.clamp(64, 512))
        : limitFor(text);
    final inputLimit = background
        ? StudioBudget.input(capacityFor(outputLimit), outputLimit)
        : allowance(outputLimit);
    final long = externalLimit != null && !background;
    final countLimit = long ? maxHistory : StudioBudget.maxTurns;
    int packedCost(StudioTurn turn) {
      if (!long) return cost(turn);
      if (turn.question.length + turn.answer.length >= 448) return 512;
      return cost(turn).clamp(0, 512);
    }

    int used = utf8.encode(text.trim()).length;
    final indices = <int>[];
    final retained = <int>[];
    if (manual case final picked?) {
      for (final n in picked.toList()..sort()) {
        if (n < 1 || n > turns.length) throw const FormatException('所选历史已经变化。');
        indices.add(n);
        used += packedCost(turns[n - 1]);
      }
    } else if (pinsCurrent(turns)) {
      for (final n in pins) {
        indices.add(n);
        used += packedCost(turns[n - 1]);
      }
      for (int i = turns.length; i > 0 && indices.length < countLimit; i--) {
        if (recentSource != null &&
            (!recentDevice ||
                turns[i - 1].usage?.selection.protocol != recentSource)) {
          break;
        }
        if (isPartial(turns[i - 1])) break;
        if (_pins.containsKey(i)) continue;
        final delta = packedCost(turns[i - 1]);
        if (used + delta > inputLimit) break;
        indices.add(i);
        used += delta;
      }
      indices.sort();
      if (!remote &&
          focusHistory &&
          recentSource == null &&
          indices.length < turns.length &&
          indices.isNotEmpty &&
          used <= inputLimit &&
          indices.contains(turns.length)) {
        // Keep pins and the latest two turns. Allocate at most two historical
        // anchors; never let one oversized turn evict multiple recent turns.
        final fixed = {...pins, turns.length, turns.length - 1};
        for (final candidate in HistoryFocus.rank(turns, text, fixed)) {
          if (retained.length >= 2) break;
          if (isPartial(turns[candidate - 1])) continue;
          if (indices.contains(candidate)) {
            fixed.add(candidate);
            continue;
          }
          final bytes = cost(turns[candidate - 1]);
          final replace =
              indices.length >= StudioBudget.maxTurns ||
              used + bytes > inputLimit;
          if (replace) {
            final drop = indices
                .where(
                  (i) =>
                      !fixed.contains(i) &&
                      i > candidate &&
                      used + bytes - cost(turns[i - 1]) <= inputLimit,
                )
                .firstOrNull;
            if (drop == null) continue;
            indices.remove(drop);
            used -= cost(turns[drop - 1]);
          }
          if (used + bytes > inputLimit) continue;
          indices.add(candidate);
          fixed.add(candidate);
          retained.add(candidate);
          used += bytes;
        }
        indices.sort();
        retained.sort();
      }
    } else {
      return (
        retained: const <int>[],
        selection: StudioContext(
          ordinals: Uint32List(0),
          protocol: protocol,
          outputLimit: outputLimit,
        ),
        bytes: used,
        valid: false,
      );
    }
    final selection = StudioContext(
      ordinals: Uint32List.fromList(indices),
      protocol: protocol,
      outputLimit: outputLimit,
    );
    return (
      selection: selection,
      retained: List<int>.unmodifiable(retained),
      bytes: used,
      valid:
          supportedLimits.contains(outputLimit) &&
          inputLimit > 0 &&
          used <= inputLimit &&
          indices.every((n) => !isPartial(turns[n - 1])) &&
          indices.length <= countLimit,
    );
  }
}

/// Only render ranges for excluded turns. No omitted content is copied.
String omittedHistory(int count, List<int> selected) {
  final included = selected.toSet();
  final ranges = <String>[];
  for (int n = 1; n <= count; n++) {
    if (included.contains(n)) continue;
    final start = n;
    while (n < count && !included.contains(n + 1)) {
      n++;
    }
    ranges.add(start == n ? '$n' : '$start–$n');
  }
  return ranges.join('、');
}

class ContextPicker extends StatelessWidget {
  const ContextPicker({
    super.key,
    required this.turns,
    required this.draft,
    required this.options,
    this.remote = false,
    this.destination,
    this.onSources,
    required this.onUpdate,
    required this.onClose,
  });
  final TurnChoices options;
  final bool remote;
  final String? destination;
  final VoidCallback? onSources;
  final List<StudioTurn> turns;
  final String draft;
  final VoidCallback onUpdate, onClose;

  @override
  Widget build(BuildContext context) {
    final plan = options.plan(turns, draft, remote: remote);
    final picks = plan.selection.ordinals;
    final output = plan.selection.outputLimit;
    final allowance = options.allowance(output);
    final expandedBytes = options.externalLimit == null
        ? plan.bytes
        : picks.fold<int>(
            utf8.encode(draft.trim()).length,
            (n, i) => n + TurnChoices.cost(turns[i - 1]),
          );
    final pinned = options.pins;
    final first = options.firstEligible(turns);
    final omitted = omittedHistory(turns.length, picks);
    final theme = Theme.of(context);
    return ListView(
      key: const ValueKey('studio-context-editor'),
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            Expanded(child: Text('本轮上下文', style: theme.textTheme.titleMedium)),
            TextButton(onPressed: onClose, child: const Text('返回对话')),
          ],
        ),
        if (destination != null)
          Text(
            destination!,
            key: const ValueKey('studio-approved-path'),
            style: theme.textTheme.bodySmall,
          ),
        if (!remote) const Text('手选历史只对本轮有效，选中的回答可能包含更早的信息。'),
        if (onSources != null)
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              key: const ValueKey('context-sources'),
              onPressed: onSources,
              icon: const Icon(Icons.library_books_outlined),
              label: const Text('项目摘要与引用'),
            ),
          ),
        if (remote)
          SwitchListTile(
            key: const ValueKey('studio-same-device-context'),
            contentPadding: EdgeInsets.zero,
            title: const Text('在这条会话中连续对话'),
            subtitle: Text(
              options.externalLimit == null
                  ? '仅自动引用这台设备上此模型最近的问答'
                  : '仅引用同一提供商和模型的最近问答',
            ),
            value: options.recentDevice,
            onChanged: (enabled) {
              options.useRecentDevice(enabled);
              onUpdate();
            },
          ),
        RouteControls(
          protocol: remote ? null : options.protocol,
          limit: options.outputLimit,
          autoLabel: options.externalLimit == null ? '自动分配' : '使用模型上限',
          chatLimits: {
            ...options.supportedLimits,
            if (options.outputLimit > 0) options.outputLimit,
          }.toList(),
          onProtocol: (p) {
            options.protocol = p;
            if (!options.supportedLimits.contains(options.outputLimit)) {
              options.outputLimit = 0;
            }
            onUpdate();
          },
          onLimit: (v) {
            options.outputLimit = v;
            onUpdate();
          },
        ),
        Text(
          '引用 ${picks.length} / ${options.maxHistory} 轮 · ${expandedBytes > allowance && plan.valid ? "较早的长内容将按问题摘录" : "问题和历史 $expandedBytes / $allowance 字节"}',
          style: theme.textTheme.labelLarge?.copyWith(
            color: plan.valid ? null : theme.colorScheme.error,
          ),
        ),
        if (options.externalLimit case final ceiling?)
          Text('外部模型 · 本轮最多 $output tokens · 可选至 $ceiling，实际以接口为准'),
        if (options.capacityFor(output) case final capacity?)
          Text('模型上下文 $capacity tokens · 预留输出 $output tokens · 按 UTF-8 保守估算'),
        if (!remote &&
            (turns.length > StudioBudget.maxTurns ||
                plan.retained.isNotEmpty) &&
            options.manual == null)
          SwitchListTile(
            key: const ValueKey('context-focus-history'),
            contentPadding: EdgeInsets.zero,
            title: const Text('长会话优先保留相关要求'),
            subtitle: Text(
              plan.retained.isEmpty
                  ? '本机最多保留两轮较早的决定、约束或待办，固定轮次优先。'
                  : '已保留第 ${plan.retained.join("、")} 轮的完整问答，可在下方核对。',
            ),
            value: options.focusHistory,
            onChanged: (enabled) {
              options.focusHistory = enabled;
              onUpdate();
            },
          ),
        if (omitted.isNotEmpty)
          Text(
            '未引用第 $omitted 轮',
            key: const ValueKey('studio-context-omitted'),
          ),
        if (pinned.isNotEmpty)
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: Text('已固定第 ${pinned.join("、")} 轮'),
            subtitle: const Text('优先引用完整问答，剩余额度留给最近几轮。切换会话、模型或改为手选时清除。'),
            trailing: TextButton(
              onPressed: () {
                options.clearPins();
                onUpdate();
              },
              child: const Text('清除固定'),
            ),
          ),
        if (draft.trim().isNotEmpty || picks.isNotEmpty)
          ExpansionTile(
            key: const ValueKey('studio-context-preview'),
            tilePadding: EdgeInsets.zero,
            title: Text(
              options.externalLimit != null
                  ? '查看引用来源'
                  : remote
                  ? '核对本轮设备输入'
                  : '核对本轮本机输入',
            ),
            children: [
              for (final i in picks)
                ListTile(
                  title: Text('第 $i 轮'),
                  subtitle: SelectableText(
                    '问：${turns[i - 1].question}\n答：${turns[i - 1].answer}',
                  ),
                ),
              ListTile(
                title: const Text('本轮问题'),
                subtitle: SelectableText(draft.trim()),
              ),
            ],
          ),
        if (!plan.valid)
          Text(
            options.pinsCurrent(turns)
                ? '请减少引用或缩短问题，超限时不会发送。'
                : '固定的问答或设备已变化，请清除固定后重新核对。',
            style: TextStyle(color: theme.colorScheme.error),
          ),
        if (turns.isNotEmpty) ...[
          Wrap(
            spacing: 8,
            children: [
              if (!remote)
                ChoiceChip(
                  label: const Text('自动选最近几轮'),
                  selected:
                      options.manual == null &&
                      (!options.focusHistory ||
                          turns.length <= options.maxHistory),
                  onSelected: (_) {
                    options.manual = null;
                    options.focusHistory = false;
                    onUpdate();
                  },
                ),
              ChoiceChip(
                label: const Text('不引用历史'),
                selected: options.manual?.isEmpty == true,
                onSelected: (_) {
                  options.useRecentDevice(false);
                  onUpdate();
                },
              ),
            ],
          ),
          for (int n = turns.length; n > 0; n--)
            CheckboxListTile(
              key: ValueKey('studio-pick-$n'),
              contentPadding: EdgeInsets.zero,
              value: picks.contains(n),
              onChanged:
                  isPartial(turns[n - 1]) ||
                      !picks.contains(n) && picks.length >= options.maxHistory
                  ? null
                  : (v) {
                      final picked = options.manual ??= picks.toSet();
                      options.clearPins();
                      options.recentDevice = false;
                      if (v == true) {
                        picked.add(n);
                      } else {
                        picked.remove(n);
                      }
                      onUpdate();
                    },
              title: Text(
                '第 $n 轮 · ${turns[n - 1].question}',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              subtitle: Text(
                turns[n - 1].answer,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              secondary:
                  options.manual == null &&
                      n >= first &&
                      !isPartial(turns[n - 1])
                  ? IconButton(
                      key: ValueKey('studio-pin-turn-$n'),
                      tooltip: pinned.contains(n) ? '取消固定第 $n 轮' : '优先引用第 $n 轮',
                      onPressed:
                          pinned.length >= StudioBudget.maxTurns &&
                              !pinned.contains(n)
                          ? null
                          : () {
                              options.togglePin(turns, n);
                              onUpdate();
                            },
                      icon: Icon(
                        pinned.contains(n)
                            ? Icons.push_pin
                            : Icons.push_pin_outlined,
                      ),
                    )
                  : null,
            ),
        ],
      ],
    );
  }
}

class TurnUsage extends StatelessWidget {
  const TurnUsage(this.usage, {super.key});
  final StudioUsage usage;
  @override
  Widget build(BuildContext context) {
    final s = usage.selection;
    final history = s.ordinals.isEmpty
        ? '未引用历史'
        : '引用第 ${s.ordinals.join("、")} 轮';
    final protocol = s.protocol.startsWith('https:')
        ? '外部 HTTPS'
        : s.protocol.replaceFirst('partial:', '').startsWith('owned:')
        ? '自有设备 · ${ownedModelLabel(s.protocol.split(":").last)}'
        : s.protocol == 'responses'
        ? 'Responses'
        : 'Chat Completions';
    return Text(
      '$protocol · $history · ${usage.elapsedMs} ms · 输入 ${usage.inputTokens ?? "未报告"} · 输出 ${usage.outputTokens ?? "未报告"} / ${s.outputLimit} tokens',
      style: Theme.of(context).textTheme.bodySmall,
    );
  }
}
