// Joint rehearsal. Two real client processes share only the disposable
// Orange profile. Project input is fixed test data; no real project is used.
import 'dart:convert';
import 'dart:io';

import 'package:orange_desktop/mission_review.dart';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/memory_controller.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/api/goals.dart';
import 'package:orange_desktop/src/rust/api/memory.dart' as mem;

const note = 'Keep public signatures unchanged.';
const scope = 'batch-rules';
const objective = 'Fix two Dart arithmetic functions.';

MissionPlan _plan({
  String engine = 'codex',
  int budget = 640,
  bool parallel = false,
}) {
  AgentAssignment role(
    String slot,
    String role,
    String prompt,
    List<String> inputs,
    String required,
  ) => AgentAssignment(
    slot: slot,
    role: role,
    instruction: prompt,
    inputs: inputs,
    requiredText: required,
    forbiddenText: '',
    limit: 128,
    repairOnce: false,
  );
  return MissionPlan(
    engine: engine,
    parallel: parallel ? true : null,
    objective: objective,
    budget: budget,
    automatic: false,
    delaySeconds: 0,
    windowSeconds: 3600,
    assignments: [
      role(
        'plan',
        'planner',
        'Name the two operations to implement: addition and multiplication. Use one short line.',
        [],
        'addition',
      ),
      role(
        'sum',
        'writer',
        dartWriterInstruction(
          'Write a one-line Dart function int add(int a, int b) using => to return the sum of a and b.',
        ),
        ['plan'],
        'int add',
      ),
      role(
        'product',
        'writer',
        dartWriterInstruction(
          'Write a one-line Dart function int combine(int a, int b) using => to return the product of a and b.',
        ),
        ['plan'],
        'int combine',
      ),
      role(
        'review',
        'critic',
        'Check that the two functions use addition and multiplication. Identify both operators briefly.',
        ['sum', 'product'],
        'addition',
      ),
      role(
        'report',
        'editor',
        'Summarize the two changes in a single sentence beginning with Dart.',
        ['review', 'sum', 'product'],
        'Dart',
      ),
    ],
  );
}

class RoleFixture {
  RoleFixture(this.handle, this.project)
    : memory = MemoryController(NativeMemoryCommands(handle));
  final String handle, project;
  final MemoryController memory;
  late StudioProject current;
  late Mission mission;
  late mem.GoalMemoryTarget binding;
  final denied = throwsA(isA<BridgeError>());

  Future<StudioRecovery> index() => studioTaskRecovery(
    handle: handle,
    projectId: project,
    revision: current.revision,
  );
  Future<void> rule() async {
    final fresh = await mem.readGoalMemory(
      handle: handle,
      target: binding,
      selection: memory.selection!,
    );
    expect(fresh.text, note);
  }

  Future<void> setup(bool resume) async {
    addTearDown(() async {
      await memory.closeAccess();
      memory.dispose();
    });
    await memory.refresh();
    if (!resume) await memory.createScope(scope, false);
    await memory.chooseScope(scope);
    await memory.open(write: !resume);
    expect(memory.error, isNull);
    await createStudioSession(handle: handle, projectId: project);
    current = (await studioProjects(handle: handle))
        .singleWhere((v) => v.id == project);
    Future<mem.GoalMemoryTarget> card(bool all) async =>
        (await mem.listGoalMemoryCardsV3(
          handle: handle,
          projectId: project,
          projectRevision: current.revision,
          includeUnbound: all,
        )).single.target;
    if (!resume) {
      memory.beginNew();
      await memory.prepare(title: 'Review rule', content: note, enabled: true);
      await memory.approve();
      await memory.readEntry(memory.entries.single);
      await createTextGoal(
        handle: handle,
        objective: objective,
        criterion: 'Dart',
      );
      await mem.bindGoalMemoryV3(
        handle: handle,
        target: await card(true),
        selection: memory.selection!,
        excerpt: memory.chatReference()!.excerpt!,
        confirmed: true,
      );
    }
    binding = await card(false);
    await rule();
    final snapshot = await index();
    expect(snapshot.goals.single.id, binding.goalId);
    expect(snapshot.runs, isEmpty);
    if (!resume) {
      expect(snapshot.batch, isNull);
      await expectLater(
        createMission(handle: handle, plan: _plan(budget: 639)),
        denied,
      );
      await expectLater(
        createMission(
          handle: handle,
          plan: _plan(engine: 'unsupported'),
        ),
        denied,
      );
      final draft = await createMission(handle: handle, plan: _plan());
      expect(draft.plan.engine, startsWith('codex.text.v1.'));
      await expectLater(
        approveMission(
          handle: handle,
          id: draft.id,
          revision: draft.revision,
          approval: 'wrong',
        ),
        denied,
      );
      mission = await approveMission(
        handle: handle,
        id: draft.id,
        revision: draft.revision,
        approval: draft.approval,
      );
      await run(0);
      await run(1);
      final summary = (await index()).missions.single;
      expect([summary.completed, summary.spent], [2, mission.spent]);
      debugPrint('ROLES_SAVED engine=codex tasks=5 completed=2');
    } else {
      expect(current.sessions, 2);
      expect([snapshot.batch!.completed, snapshot.batch!.used], [1, 1]);
      final summary = snapshot.missions.single;
      expect(summary.completed, 2);
      mission = await loadMissionRevision(
        handle: handle,
        id: summary.id,
        revision: summary.revision,
      );
      expect(mission.spent, summary.spent);
      expect((await index()).missions.single, summary);
      expect(mission.progress.map((s) => s.attempts), [1, 1, 0, 0, 0]);
      await run(2);
    }
  }

  Future<void> run(int i) async {
    await rule();
    final previous = mission;
    mission = await advanceMission(
      handle: handle,
      id: previous.id,
      revision: previous.revision,
      automatic: false,
    );
    final step = mission.progress[i];
    expect(step.state, 'passed', reason: 'slot $i issue=${step.issue}');
    expect(step.attempts, 1);
    expect(
      mission.spent,
      mission.progress.fold<int>(0, (sum, p) => sum + p.spent),
    );
    expect(mission.spent, lessThanOrEqualTo(mission.plan.budget));
    expect(mission.plan.engine, previous.plan.engine);
    expect(
      mission.progress.map((p) => p.request).whereType<String>().toSet().length,
      i + 1,
    );
    await expectLater(
      advanceMission(
        handle: handle,
        id: mission.id,
        revision: previous.revision,
        automatic: false,
      ),
      denied,
    );
  }

  // Only two literal, synthetic expressions are allowed through this test.
  // Extract at most one whole fenced block; no arbitrary code execution.
  String verifyWriters(String draft) {
    final rows = jsonDecode(draft) as List;
    final candidates = rows.map((r) => r['after'] as String).toList();
    expect(
      agreesWithWriters(mission, candidates),
      isTrue,
      reason:
          'Synthetic arithmetic outputs: ${mission.progress.skip(1).take(2).map((s) => s.output).toList()}',
    );
    expect(agreesWithWriters(mission, candidates.reversed.toList()), isFalse);
    expect(agreesWithWriters(mission, [candidates.first, 'changed']), isFalse);
    return draft;
  }

  // Wait for a committed reservation instead of racing the CLI with a sleep.
  // The actor is busy executing the turn, so observe the test DB read-only.
  Future<void> cancelRunning() async {
    final draft = await createMission(handle: handle, plan: _plan());
    final active = await approveMission(
      handle: handle,
      id: draft.id,
      revision: draft.revision,
      approval: draft.approval,
    );
    final root = Platform.environment['ORANGE_CHAT_FIXTURE']!;
    expect(RegExp(r'^[0-9a-f-]{36}$').hasMatch(active.id), isTrue);
    final pending = advanceMission(
      handle: handle,
      id: active.id,
      revision: active.revision,
      automatic: false,
    );
    final end = DateTime.now().add(const Duration(seconds: 15));
    while (true) {
      final result = await Process.run('/usr/bin/sqlite3', [
        '-readonly',
        '-cmd',
        '.timeout 500',
        '$root/client/personal-jobs.sqlite',
        "SELECT json_extract(body, '\$.state') FROM missions_v1 WHERE id='${active.id}'",
      ]);
      expect(result.exitCode, 0);
      if ((result.stdout as String).trim() == 'uncertain') break;
      if (DateTime.now().isAfter(end)) fail('missing mission reservation');
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
    final cancelled = await controlMission(
      handle: handle,
      id: active.id,
      revision: active.revision,
      action: 'cancel',
    );
    final interrupted = await pending;
    expect(interrupted.state, 'uncertain');
    expect(cancelled.state, 'cancelled');
    expect(cancelled.spent, active.plan.assignments.first.limit);
    expect(cancelled.progress.map((p) => p.attempts), [1, 0, 0, 0, 0]);
    expect(cancelled.progress.first.output, isNull);
    await expectLater(
      advanceMission(
        handle: handle,
        id: active.id,
        revision: cancelled.revision,
        automatic: false,
      ),
      denied,
    );
    expect(
      (await loadMission(handle: handle, id: active.id)).revision,
      cancelled.revision,
    );
    debugPrint('ROLES_CANCEL reserved=true output=false replay=denied');
  }

  Future<void> finish(ProjectReportView report) async {
    expect(report.phase, 'proposed');
    expect([report.recheckedPassed, report.recheckedFailed], [4, 0]);
    await run(3);
    await run(4);
    expect(mission.state, 'review');
    expect(mission.progress.last.output, contains('Dart'));
    expect(mission.progress.map((s) => s.attempts), [1, 1, 1, 1, 1]);
    expect(mission.plan.assignments[1].inputs, ['plan']);
    expect(mission.plan.assignments[2].inputs, ['plan']);
    final summary = (await index()).missions.single;
    expect(summary.completed, 5);
    expect(summary.spent, mission.spent);
    debugPrint(
      'ROLES_VERIFIED recovered=2 total=5 tokens=${summary.spent}/${summary.budget} isolation=4/4',
    );
    final draft = await createMission(handle: handle, plan: _plan());
    final active = await approveMission(
      handle: handle,
      id: draft.id,
      revision: draft.revision,
      approval: draft.approval,
    );
    final cancelled = await controlMission(
      handle: handle,
      id: active.id,
      revision: active.revision,
      action: 'cancel',
    );
    expect(cancelled.state, 'cancelled');
    await expectLater(
      advanceMission(
        handle: handle,
        id: active.id,
        revision: active.revision,
        automatic: false,
      ),
      denied,
    );
    expect((await loadMission(handle: handle, id: draft.id)).spent, 0);
    await cancelRunning();
    expect((await index()).missions.single.id, mission.id);
    await memory.closeAccess();
    await expectLater(
      mem.readGoalMemory(
        handle: handle,
        target: binding,
        selection: const mem.MemorySelection(
          scopeId: scope,
          sessionToken: 'stale',
          sources: mem.MemorySources(workspaceIds: [], memoryTokens: []),
        ),
      ),
      denied,
    );
  }
}

void registerParallelCodex(String root, String Function() session) {
  test('isolated Codex writers reserve together and converge once', () async {
    final handle = session();
    final template = await suggestMissionGraph(
      objective: '准备材料；核对风险',
      requiredText: '结论',
      codex: true,
    );
    expect(template.parallel, isTrue);
    expect(template.assignments.map((a) => a.role), [
      'planner',
      'writer',
      'writer',
      'critic',
      'editor',
    ]);
    expect(template.assignments[2].inputs, ['plan']);
    expect(await listMissions(handle: handle), isEmpty);
    final draft = await createMission(
      handle: handle,
      plan: _plan(parallel: true),
    );
    var current = await approveMission(
      handle: handle,
      id: draft.id,
      revision: draft.revision,
      approval: draft.approval,
    );
    Future<Mission> advance(Mission m) => advanceMission(
      handle: handle,
      id: m.id,
      revision: m.revision,
      automatic: false,
    );
    current = await advance(current);
    expect(current.progress.map((p) => p.state), [
      'passed',
      'ready',
      'ready',
      'waiting',
      'waiting',
    ]);
    final prior = current;
    final pending = advance(current);
    final end = DateTime.now().add(const Duration(seconds: 20));
    expect(RegExp(r'^[0-9a-f-]{36}$').hasMatch(current.id), isTrue);
    while (true) {
      final db = await Process.run('/usr/bin/sqlite3', [
        '-readonly',
        '-cmd',
        '.timeout 500',
        '$root/client/personal-jobs.sqlite',
        "SELECT body FROM missions_v1 WHERE id='${current.id}'",
      ]);
      expect(db.exitCode, 0);
      final record = jsonDecode(db.stdout as String);
      final jobs = record['progress'] as List;
      if (jobs[1]['state'] == 'uncertain' && jobs[2]['state'] == 'uncertain') {
        expect(record['spent'], prior.spent + 256);
        expect(jobs[1]['request'], isNot(jobs[2]['request']));
        break;
      }
      if (DateTime.now().isAfter(end)) fail('two reservations not observed');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    current = await pending;
    expect(current.progress.map((p) => p.state), [
      'passed',
      'passed',
      'passed',
      'ready',
      'waiting',
    ]);
    expect(current.progress[1].output, contains('int add'));
    expect(current.progress[2].output, contains('int combine'));
    await expectLater(advance(prior), throwsA(isA<BridgeError>()));
    current = await advance(current);
    current = await advance(current);
    expect(current.state, 'review');
    expect(current.progress.map((p) => p.attempts), [1, 1, 1, 1, 1]);
    expect(current.spent, current.progress.fold<int>(0, (n, p) => n + p.spent));
    expect(current.spent, lessThanOrEqualTo(draft.plan.budget));
    expect(current.progress.last.output, contains('Dart'));
    debugPrint(
      'CODEX_PARALLEL plan=5 claimed=2 distinct=true stale=denied merged=true tokens=${current.spent}/${draft.plan.budget}',
    );
  }, timeout: const Timeout(Duration(minutes: 3)));
}
