import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/studio_context.dart';

void main() {
  final turns = List.generate(
    12,
    (i) => StudioTurn(question: 'q$i', answer: 'a$i'),
  );
  test(
    'automatic selection stops at the first gap and never fragments UTF-8',
    () {
      final choices = TurnChoices();
      expect(choices.plan(turns, 'next').selection.ordinals, [
        5,
        6,
        7,
        8,
        9,
        10,
        11,
        12,
      ]);
      final rows = [
        turns.first,
        StudioTurn(question: 'q', answer: '李' * 1000),
        turns.last,
      ];
      final plan = choices.plan(rows, '橙');
      expect(plan.selection.ordinals, [3]);
      expect(plan.bytes, 3 + 3 + 3 + 64);
      choices.manual = {3, 1};
      expect(choices.plan(rows, 'x').selection.ordinals, [1, 3]);
      expect(choices.plan(rows, '橙' * 990).valid, isFalse);
      choices.manual = {};
      expect(choices.plan(rows, '橙' * 1000).valid, isTrue);
      expect(choices.plan(rows, '橙' * 1001).valid, isFalse);
    },
  );
  test(
    'manual selection rejects a shortened history and oversized batches',
    () {
      final choices = TurnChoices()..manual = {12};
      expect(
        () => choices.plan(turns.take(11).toList(), 'test'),
        throwsFormatException,
      );
      choices.manual = {for (int i = 1; i <= 9; i++) i};
      expect(choices.plan(turns, 'test').valid, isFalse);
    },
  );
  testWidgets(
    'narrow context settings allow removing and restoring the selected turns',
    (t) async {
      final choices = TurnChoices();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 275,
              height: 390,
              child: StatefulBuilder(
                builder: (context, setState) => ContextPicker(
                  turns: turns,
                  draft: 'hello',
                  options: choices,
                  onUpdate: () => setState(() {}),
                  onClose: () {},
                ),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await tap(find.text('不引用历史'));
      expect(choices.manual, isEmpty);
      await tap(find.byKey(const ValueKey('studio-pick-12')));
      expect(choices.manual, {12});
      await t.scrollUntilVisible(find.text('自动选最近几轮'), -90);
      await tap(find.text('自动选最近几轮'));
      expect(choices.manual, isNull);
      expect(t.takeException(), isNull);
    },
  );
}
