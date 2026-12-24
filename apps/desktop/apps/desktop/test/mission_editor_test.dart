import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/mission_editor.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';

void main() {
  Future<void> mount(
    WidgetTester t,
    ValueChanged<MissionPlan> save, {
    MissionPlan? from,
    List<String> instructions = const [],
  }) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(
              width: 345,
              child: MissionEditor(
                objective: 'Draft brief',
                requiredText: 'orange',
                instructions: instructions,
                source: from,
                save: (p) async => save(p),
                cancel: () {},
              ),
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.pumpAndSettle();
    await t.tap(f);
    await t.pumpAndSettle();
  }

  if (const bool.fromEnvironment('ORANGE_CODEX_PREVIEW')) {
    testWidgets(
      'explicit Codex selection creates two separately scoped branches',
      (t) async {
        MissionPlan? saved;
        await mount(t, (plan) => saved = plan);
        await tap(t, find.byKey(const ValueKey('mission-codex')));
        await tap(t, find.byKey(const ValueKey('mission-split')));
        expect(saved, isNull);
        await tap(t, find.text('保存并核对计划'));
        final plan = saved!;
        expect(plan.engine, 'codex');
        expect(plan.automatic, false);
        final steps = plan.assignments;
        expect(steps.map((a) => a.role), [
          'planner',
          'writer',
          'writer',
          'critic',
          'editor',
        ]);
        for (final i in [1, 2]) {
          expect(steps[i].inputs, [steps[0].slot]);
        }
        expect(steps[3].inputs, containsAll([steps[1].slot, steps[2].slot]));
        expect(
          steps.last.inputs,
          containsAll([steps[1].slot, steps[2].slot, steps[3].slot]),
        );
      },
    );
  }
  testWidgets(
    'independent branches meet in a reviewed editor and manual mode is the default',
    (t) async {
      MissionPlan? saved;
      await mount(t, (v) => saved = v);
      expect(saved, isNull);
      await tap(t, find.text('保存并核对计划'));
      final plan = saved!;
      expect(plan.assignments.map((a) => a.role), [
        'planner',
        'writer',
        'critic',
        'editor',
      ]);
      expect(plan.assignments[1].inputs, ['step_1']);
      expect(plan.assignments[2].inputs, ['step_1']);
      expect(plan.assignments.last.inputs, ['step_2', 'step_3']);
      expect(plan.assignments.last.requiredText, 'orange');
      expect(plan.automatic, isFalse);
      expect(t.takeException(), isNull);
    },
  );
  testWidgets(
    'removing a dependency clears its quotation requirement and copies lose automation',
    (t) async {
      MissionPlan? saved;
      await mount(t, (v) => saved = v);
      await tap(t, find.byKey(const ValueKey('mission-quote-1-0')));
      await tap(t, find.text('步骤 1 · 规划').last);
      await tap(t, find.byKey(const ValueKey('mission-auto')));
      await tap(t, find.text('保存并核对计划'));
      final original = saved!;
      expect(original.assignments[1].quoteInput, 'step_1');
      expect(original.automatic, isTrue);
      await t.pumpWidget(const SizedBox());
      await mount(t, (v) => saved = v, from: original);
      await tap(t, find.byKey(const ValueKey('mission-dep-1-0')));
      await tap(t, find.text('保存并核对计划'));
      expect(saved!.automatic, isFalse);
      expect(saved!.assignments[1].inputs, isEmpty);
      expect(saved!.assignments[1].quoteInput, isNull);
    },
  );
  testWidgets(
    'legacy instructions remain editable and get an explicit critic and editor',
    (t) async {
      MissionPlan? saved;
      await mount(t, (v) => saved = v, instructions: ['outline', 'draft']);
      await t.enterText(
        find.byKey(const ValueKey('mission-task-1')),
        'Revised brief',
      );
      await t.pumpAndSettle();
      await tap(t, find.text('保存并核对计划'));
      expect(saved!.assignments[1].instruction, 'Revised brief');
      expect(saved!.assignments[2].inputs, ['step_2']);
      expect(saved!.assignments[3].inputs, ['step_2', 'step_3']);
    },
  );
}
