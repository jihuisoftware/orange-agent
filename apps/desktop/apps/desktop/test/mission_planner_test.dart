import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/mission_planner.dart';

void main() {
  test('malformed structured plans can be replaced only by consecutive numbered text', () {
    final plan = MissionPlanner.numbered(
      '1. Prepare options\n2. Estimate costs\n3. Review both',
      'report',
      'ok',
      false,
    );
    expect(plan.assignments[2].inputs, ['work_1', 'work_2']);
    expect(plan.assignments[2].role, 'critic');
    expect(plan.automatic, isFalse);
    expect(
      () => MissionPlanner.numbered(
        '1. First task\n4. Noncontiguous',
        'report',
        'ok',
        false,
      ),
      throwsFormatException,
    );
    expect(
      () => MissionPlanner.numbered(
        '1. First task\n2. Second\n{"auto":true}',
        'report',
        'ok',
        false,
      ),
      throwsFormatException,
    );
  });

  test(
    'separate roles may share the approved goal but no extra grants or time',
    () {
      final plan = MissionPlanner.parse(
        '[["writer","pricing",[]],["writer","costs",[]],["critic","compare",[1,2]]]',
        'cost study',
        'result',
        true,
      );
      expect(plan.assignments[2].inputs, ['work_1', 'work_2']);
      expect(plan.parallel, true);
      expect(plan.assignments.last.inputs, ['work_1', 'work_2', 'work_3']);
      expect(plan.assignments.last.requiredText, 'result');
      expect(plan.automatic, isFalse);
      expect(plan.delaySeconds, 0);
      expect(plan.engine, 'codex');
      final linear = MissionPlanner.parse(
        '[["writer","first",[]],["writer","second",[1]]]',
        'work',
        'answer',
        false,
      );
      expect(linear.parallel, isNot(true));
      expect(linear.engine, isNull);
    },
  );
  test('cycle, repeated dependency, commands, additional authority and invalid data never become a plan', () {
    for (final value in [
      '[["writer","one",[2]],["writer","two",[1]]]',
      '[["writer","one",[]],["writer","two",[1,1]]]',
      '[["shell","one",[]],["writer","two",[1]]]',
      '[["writer","one",[]],["writer","two",[],{"automatic":true}]]',
      '[["writer","one",[]],["writer","one",[]]]',
      '[["writer","one",[]],["writer","two",[false]]]',
      '{"tasks":[],"approved":true}',
    ]) {
      expect(
        () => MissionPlanner.parse(value, 'work', 'ok', false),
        throwsFormatException,
      );
    }
  });
}
