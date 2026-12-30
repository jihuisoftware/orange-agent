import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/memory_fact.dart';
import 'package:orange_desktop/task_preview.dart';

void main() {
  test('recognizes personal declarations locally, preserves negation and collapses repeats', () {
    final values = MemoryFact.suggest(
      '以后请使用中文。决定：桌面=Flutter；约束：部署地区=日本。待办：发布=等待确认。以后请使用中文。',
    );
    expect(values.map((f) => f.kind), [
      'language',
      'decision',
      'constraint',
      'todo',
    ]);
    expect(MemoryFact.suggest('记住，以后优先用 Rust').single.kind, 'coding');
    expect(MemoryFact.suggest('请记住，以后优先用 Rust').single.body, '请记住，以后优先用 Rust');
    expect(values[2].body, '部署地区=日本');
    expect(MemoryFact.suggest('本项目禁止删除原件').single.body, contains('禁止删除原件'));
    expect(MemoryFact.suggest('我们决定桌面采用 Flutter').single.bucket, 'decision#桌面');
  });
  test(
    'never suggests writing private content, examples, questions, or opt-outs',
    () {
      for (final text in [
        '约束：密码=12345',
        '以后只用中文？',
        '[仅本机] 以后用中文',
        '不要记住。决定：方案=甲',
        '例如。待办：范围=部署',
        '决定：网站=https://example.org',
      ]) {
        expect(MemoryFact.suggest(text), isEmpty, reason: text);
      }
    },
  );
  testWidgets(
    'only an authorized editor offers a save and aggregate hints never include raw text',
    (t) async {
      int requests = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TaskPreview(
              text: '以后用中文回答',
              available: const TaskAvailability(
                canRecall: true,
                canRecord: true,
              ),
              loadRecall: () async {
                requests++;
                return (count: 2, conflict: true);
              },
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      expect(requests, 1);
      expect(find.text('核对 2 条相关记忆 · 有冲突'), findsOneWidget);
      expect(find.byKey(const ValueKey('task-remember')), findsOneWidget);
      expect(
        TaskPlan(
          '以后用中文回答',
          TaskIntent.general,
          const TaskAvailability(canRecall: true),
        ).permits(TaskDestinationChoice.remember),
        isFalse,
      );
    },
  );
}
