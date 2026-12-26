import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/mission_review.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';

String code(int i) => 'int f$i(int a) => a + $i;';

Mission graph(
  int count, {
  bool overlap = false,
  bool conflict = false,
  bool cross = false,
}) {
  AgentAssignment role(String slot, String name, List<String> inputs) =>
      AgentAssignment(
        slot: slot,
        role: name,
        instruction: 'produce $slot',
        inputs: inputs,
        requiredText: '',
        forbiddenText: '',
        limit: 64,
        repairOnce: false,
      );
  final writers = [for (int i = 0; i < count; i++) 'writer$i'];
  final split = (count + 1) ~/ 2;
  final tasks = [
    role('plan', 'planner', []),
    for (final (i, writer) in writers.indexed)
      role(writer, 'writer', [if (cross && i == 1) 'writer0' else 'plan']),
    if (count == 2)
      role('review', 'critic', writers)
    else ...[
      role('left', 'critic', writers.sublist(0, split)),
      role('right', 'critic', writers.sublist(overlap ? split - 1 : split)),
    ],
    role(
      'final',
      'editor',
      count == 2 ? ['review', ...writers] : ['left', 'right'],
    ),
  ];
  return Mission(
    id: 'fixture',
    revision: 'r',
    modelId: 'model',
    modelLabel: 'test',
    approval: 'test',
    state: 'active',
    startUnix: '1',
    expiresUnix: '1000',
    spent: 0,
    mergeConflicts: conflict ? ['cost'] : [],
    plan: MissionPlan(
      engine: 'codex.text.v1.fixture',
      objective: 'compare',
      assignments: tasks,
      parallel: true,
      budget: 1024,
      automatic: false,
      delaySeconds: 0,
      windowSeconds: 1000,
    ),
    progress: [
      for (final (i, _) in tasks.indexed)
        AgentProgress(
          state: i <= count ? 'passed' : 'waiting',
          output: i == 0
              ? 'plan'
              : i <= count
              ? code(i - 1)
              : null,
          attempts: i <= count ? 1 : 0,
          spent: 0,
          estimated: false,
        ),
    ],
  );
}

void main() {
  test(
    'two to six independent branches must match the native patch exactly',
    () {
      for (var n = 2; n <= 6; n++) {
        final expected = List.generate(n, code);
        expect(agreesWithWriters(graph(n), expected), isTrue);
        expect(
          agreesWithWriters(graph(n), expected.reversed.toList()),
          isFalse,
        );
        expect(agreesWithWriters(graph(n, cross: true), expected), isFalse);
        expect(agreesWithWriters(graph(n, conflict: true), expected), isFalse);
        expect(
          agreesWithWriters(graph(n), [...expected.take(n - 1), 'changed']),
          isFalse,
        );
      }
      expect(
        agreesWithWriters(graph(6, overlap: true), List.generate(6, code)),
        isFalse,
      );
    },
  );
}
