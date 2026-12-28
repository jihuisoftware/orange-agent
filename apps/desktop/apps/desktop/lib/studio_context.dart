import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'chat_routes.dart';
import 'owned_model.dart';
import 'src/rust/api/studio.dart';
import 'studio_budget.dart';

/// Draft-only choices. Rust resolves the ordinal list against the journal revision.
class TurnChoices {
  TurnChoices({this.localContextTokens});
  int? localContextTokens;
  int? get capacity =>
      recentSource == null ? localContextTokens : StudioBudget.pairedContext;
  int get inputLimit => StudioBudget.input(capacity, outputLimit);
  static const defaultProtocol = 'chat_completions';
  static const defaultOutputLimit = 256;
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
  // A durable remote history choice may include only contiguous turns made
  // by the same peer and weight. One-off manual picks are never persisted.
  String? recentSource;
  bool recentDevice = false;
  void useRecentDevice(bool enabled) {
    recentDevice = enabled;
    manual = enabled ? null : <int>{};
  }

  static int cost(StudioTurn t) =>
      utf8.encode(t.question).length + utf8.encode(t.answer).length + 64;
  ({StudioContext selection, int bytes, bool valid}) plan(
    List<StudioTurn> turns,
    String text,
  ) {
    int used = utf8.encode(text.trim()).length;
    final indices = <int>[];
    if (manual case final picked?) {
      for (final n in picked.toList()..sort()) {
        if (n < 1 || n > turns.length) throw const FormatException('所选历史已经变化。');
        indices.add(n);
        used += cost(turns[n - 1]);
      }
    } else {
      for (
        int i = turns.length;
        i > 0 && indices.length < StudioBudget.maxTurns;
        i--
      ) {
        if (recentSource != null &&
            (!recentDevice ||
                turns[i - 1].usage?.selection.protocol != recentSource)) {
          break;
        }
        final delta = cost(turns[i - 1]);
        if (used + delta > inputLimit) break;
        indices.insert(0, i);
        used += delta;
      }
    }
    final selection = StudioContext(
      ordinals: Uint32List.fromList(indices),
      protocol: protocol,
      outputLimit: outputLimit,
    );
    return (
      selection: selection,
      bytes: used,
      valid:
          inputLimit > 0 &&
          used <= inputLimit &&
          indices.length <= StudioBudget.maxTurns,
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
    this.onSources,
    required this.onUpdate,
    required this.onClose,
  });
  final TurnChoices options;
  final bool remote;
  final VoidCallback? onSources;
  final List<StudioTurn> turns;
  final String draft;
  final VoidCallback onUpdate, onClose;

  @override
  Widget build(BuildContext context) {
    final plan = options.plan(turns, draft);
    final picks = plan.selection.ordinals;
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
        Text(
          remote
              ? '默认只发本条。开启连续对话后，这条会话会引用同一设备、同一模型最近的连续问答。手选历史只对本轮有效。'
              : '协议和输出上限随会话保存。手选历史只对本轮有效。单独选中的回答可能包含更早的信息。',
        ),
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
            subtitle: const Text('仅自动引用这台设备上此模型最近的问答'),
            value: options.recentDevice,
            onChanged: (enabled) {
              options.useRecentDevice(enabled);
              onUpdate();
            },
          ),
        RouteControls(
          protocol: remote ? null : options.protocol,
          limit: options.outputLimit,
          onProtocol: (p) {
            options.protocol = p;
            onUpdate();
          },
          onLimit: (v) {
            options.outputLimit = v;
            onUpdate();
          },
        ),
        Text(
          '引用 ${picks.length} / ${StudioBudget.maxTurns} 轮 · 问题和历史 ${plan.bytes} / ${options.inputLimit} 字节',
          style: theme.textTheme.labelLarge?.copyWith(
            color: plan.valid ? null : theme.colorScheme.error,
          ),
        ),
        if (options.capacity case final capacity?)
          Text(
            '模型上下文 $capacity tokens · 预留输出 ${options.outputLimit} tokens · 按 UTF-8 保守估算',
          ),
        if (omitted.isNotEmpty)
          Text(
            '未引用第 $omitted 轮',
            key: const ValueKey('studio-context-omitted'),
          ),
        if (draft.trim().isNotEmpty || picks.isNotEmpty)
          ExpansionTile(
            key: const ValueKey('studio-context-preview'),
            tilePadding: EdgeInsets.zero,
            title: Text(remote ? '核对本轮设备输入' : '核对本轮本机输入'),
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
            '请减少引用或缩短问题，超限时不会发送。',
            style: TextStyle(color: theme.colorScheme.error),
          ),
        if (turns.isNotEmpty) ...[
          Wrap(
            spacing: 8,
            children: [
              if (!remote)
                ChoiceChip(
                  label: const Text('自动选最近几轮'),
                  selected: options.manual == null,
                  onSelected: (_) {
                    options.manual = null;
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
                  !picks.contains(n) && picks.length >= StudioBudget.maxTurns
                  ? null
                  : (v) {
                      final picked = options.manual ??= picks.toSet();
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
    final protocol = s.protocol.startsWith('owned:')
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
