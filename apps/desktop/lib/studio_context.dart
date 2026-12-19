import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'chat_routes.dart';
import 'owned_model.dart';
import 'src/rust/api/studio.dart';

/// Draft-only choices. Rust resolves the ordinal list against the journal revision.
class TurnChoices {
  String protocol = 'chat_completions';
  int outputLimit = 256;
  Set<int>? manual;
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
      for (int i = turns.length; i > 0 && indices.length < 8; i--) {
        final delta = cost(turns[i - 1]);
        if (used + delta > 3000) break;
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
      valid: used <= 3000 && indices.length <= 8,
    );
  }
}

class ContextPicker extends StatelessWidget {
  const ContextPicker({
    super.key,
    required this.turns,
    required this.draft,
    required this.options,
    this.remote = false,
    required this.onUpdate,
    required this.onClose,
  });
  final TurnChoices options;
  final bool remote;
  final List<StudioTurn> turns;
  final String draft;
  final VoidCallback onUpdate, onClose;

  @override
  Widget build(BuildContext context) {
    final plan = options.plan(turns, draft);
    final picks = plan.selection.ordinals;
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
              ? '默认只发送本轮问题。选中的历史将与本轮问题一起发到设备，发送前可核对全文。'
              : '仅发送到当前会话的本机模型。设置只用于这一轮，不随草稿保存。单独选中的回答可能包含更早的信息。',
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
          '引用 ${picks.length} / 8 轮 · 问题和历史 ${plan.bytes} / 3000 字节',
          style: theme.textTheme.labelLarge?.copyWith(
            color: plan.valid ? null : theme.colorScheme.error,
          ),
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
                  options.manual = {};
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
              onChanged: !picks.contains(n) && picks.length >= 8
                  ? null
                  : (v) {
                      final picked = options.manual ??= picks.toSet();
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
