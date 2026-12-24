import 'dart:async';

import 'mission_ui.dart';

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/mission_driver.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';
import 'package:orange_desktop/src/rust/api/host.dart' show BridgeError;

void registerMissions(String stage, String root, String Function() session) {
  final record = File('$root/mission.json');
  Future<Mission> reload() async {
    final rows = await listMissions(handle: session());
    return loadMission(handle: session(), id: rows.single.id);
  }

  if (stage == 'mission-create') {
    test('one durable dispatch wins an actual race and its sibling remains independent', () async {
      final handle = session();
      final code = '${10000 + Random.secure().nextInt(90000)}';
      AgentAssignment task(
        String slot,
        String role,
        String text,
        List<String> inputs,
        String must,
      ) => AgentAssignment(
        slot: slot,
        role: role,
        instruction: text,
        inputs: inputs,
        requiredText: must,
        quoteInput: inputs.contains('source') ? 'source' : null,
        forbiddenText: '',
        limit: 128,
        repairOnce: false,
      );
      final plan = MissionPlan(
        objective: 'Prepare a short verification ticket.',
        budget: 640,
        automatic: true,
        delaySeconds: 2,
        windowSeconds: 3600,
        assignments: [
          task(
            'source',
            'writer',
            'Return only this five-digit code: $code',
            [],
            code,
          ),
          task(
            'check',
            'critic',
            'Check the given code. Repeat its five digits exactly.',
            ['source'],
            '',
          ),
          task(
            'title',
            'writer',
            'Return the single word Orange.',
            [],
            'Orange',
          ),
          task(
            'ticket',
            'editor',
            'Output the title followed by the original five-digit code from source. Keep every digit.',
            ['title', 'source', 'check'],
            'Orange',
          ),
        ],
      );
      final draft = await createMission(handle: handle, plan: plan);
      expect(draft.spent, 0);
      await expectLater(
        approveMission(
          handle: handle,
          id: draft.id,
          revision: draft.revision,
          approval: 'wrong',
        ),
        throwsA(isA<BridgeError>()),
      );
      final m = await approveMission(
        handle: handle,
        id: draft.id,
        revision: draft.revision,
        approval: draft.approval,
      );
      expect(m.progress.map((p) => p.state), [
        'ready',
        'waiting',
        'ready',
        'waiting',
      ]);
      Future<Mission> go() => advanceMission(
        handle: handle,
        id: m.id,
        revision: m.revision,
        automatic: true,
      );
      await expectLater(
        go(),
        throwsA(
          isA<BridgeError>().having((e) => e.code, 'code', 'MISSION_EARLY'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 2100));
      Future<Object> attempt() async {
        try {
          return await go();
        } on BridgeError catch (e) {
          return e;
        }
      }

      final race = await Future.wait([attempt(), attempt()]);
      expect(race.whereType<BridgeError>().single.code, 'MISSION_CHANGED');
      final won = race.whereType<Mission>().single;
      expect(won.progress.first.output, contains(code));
      expect(won.progress.first.state, 'passed');
      expect(won.spent, inInclusiveRange(1, 128));
      final paused = await controlMission(
        handle: handle,
        id: won.id,
        revision: won.revision,
        action: 'pause',
      );
      expect(paused.state, 'paused');
      record.writeAsStringSync(
        jsonEncode({
          'id': m.id,
          'code': code,
          'request': won.progress.first.request,
          'spent': won.spent,
        }),
      );
      debugPrint(
        'MISSION_CREATE dispatches=1 raceRefused=true earlyRefused=true paused=true',
      );
    });
    return;
  }
  if (stage == 'mission-run') {
    test('restore, auto-dispatch remaining roles and join their receipts', () async {
      final previous = jsonDecode(record.readAsStringSync());
      final paused = await reload();
      expect(paused.id, previous['id']);
      expect(paused.state, 'paused');
      expect(paused.progress.first.request, previous['request']);
      expect(paused.spent, previous['spent']);
      final handle = session();
      final driver = MissionDriver(handle);
      addTearDown(driver.dispose);
      driver.start();
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect((await reload()).revision, paused.revision);
      final approved = await controlMission(
        handle: handle,
        id: paused.id,
        revision: paused.revision,
        action: 'resume',
      );
      final done = Completer<Mission>();
      driver.addListener(() {
        final next = driver.update;
        if (next != null && next.state != 'active' && !done.isCompleted) {
          done.complete(next);
        }
        if (driver.error != null && !done.isCompleted) {
          done.completeError(StateError(driver.error!));
        }
      });
      await driver.refresh(retry: true);
      expect(approved.state, 'active');
      final m = await done.future.timeout(const Duration(seconds: 75));
      expect(
        m.state,
        'review',
        reason:
            'Synthetic role outputs: ${jsonEncode(m.progress.map((p) => [p.issue, p.output]).toList())}',
      );
      expect(m.progress.map((p) => p.attempts), [1, 1, 1, 1]);
      expect(m.progress.first.request, previous['request']);
      expect(m.progress.map((p) => p.request).toSet(), hasLength(4));
      expect(m.progress[1].output, contains(previous['code']));
      expect(m.progress[2].output, isNot(contains(previous['code'])));
      expect(m.progress.last.output, contains(previous['code']));
      expect(m.spent, m.progress.fold<int>(0, (total, p) => total + p.spent));
      expect(m.spent, lessThanOrEqualTo(m.plan.budget));
      expect(m.progress.every((p) => !p.estimated), isTrue);
      debugPrint(
        'MISSION_RUN modelCalls=4 distinct=true merged=true isolated=true spent=${m.spent}',
      );
    }, timeout: const Timeout(Duration(minutes: 2)));
    return;
  }
  registerMissionUi(session);
  test('accept cannot run twice or restore deleted work', () async {
    final handle = session();
    final m = await reload();
    expect(m.state, 'review');
    final accepted = await controlMission(
      handle: handle,
      id: m.id,
      revision: m.revision,
      action: 'accept',
    );
    expect(accepted.state, 'accepted');
    await expectLater(
      advanceMission(
        handle: handle,
        id: m.id,
        revision: accepted.revision,
        automatic: false,
      ),
      throwsA(isA<BridgeError>()),
    );
    await expectLater(
      deleteMission(handle: handle, id: m.id, revision: m.revision),
      throwsA(isA<BridgeError>()),
    );
    await deleteMission(handle: handle, id: m.id, revision: accepted.revision);
    expect(await listMissions(handle: handle), isEmpty);
    debugPrint('MISSION_REVIEW explicit=true replayRefused=true deleted=true');
  });

  test('real validation failure consumes one correction, blocks dependents and leaves an independent role runnable', () async {
    final handle = session();
    AgentAssignment node(
      String slot,
      String role,
      String task,
      List<String> inputs, {
      String must = '',
      String forbidden = '',
      String? quote,
      bool correct = false,
    }) => AgentAssignment(
      slot: slot,
      role: role,
      instruction: task,
      inputs: inputs,
      requiredText: must,
      forbiddenText: forbidden,
      quoteInput: quote,
      repairOnce: correct,
      limit: 128,
    );
    // Contradictory evidence and exclusion requirements make a false positive impossible.
    final draft = await createMission(
      handle: handle,
      plan: MissionPlan(
        objective: 'Prepare a short verification ticket.',
        automatic: true,
        delaySeconds: 0,
        windowSeconds: 3600,
        budget: 768,
        assignments: [
          node(
            'source',
            'writer',
            'Return the single word Orange.',
            [],
            must: 'Orange',
          ),
          node(
            'review',
            'critic',
            'Review the submitted title.',
            ['source'],
            forbidden: 'Orange',
            quote: 'source',
            correct: true,
          ),
          node(
            'parallel',
            'writer',
            'Return the single word Orange.',
            [],
            must: 'Orange',
          ),
          node('deliver', 'editor', 'Produce the ticket.', [
            'review',
            'parallel',
          ], must: 'Orange'),
        ],
      ),
    );
    var m = await approveMission(
      handle: handle,
      id: draft.id,
      revision: draft.revision,
      approval: draft.approval,
    );
    Future<void> advance() async {
      m = await advanceMission(
        handle: handle,
        id: m.id,
        revision: m.revision,
        automatic: true,
      );
      expect(m.spent, lessThanOrEqualTo(m.plan.budget));
    }

    await advance();
    expect(m.progress[0].state, 'passed');
    await advance();
    expect(m.progress[1].state, 'repair');
    final first = m.progress[1].request;
    await advance();
    expect(m.progress[1].state, 'failed');
    expect(m.progress[1].request, isNot(first));
    expect(m.progress[1].attempts, 2);
    expect(m.progress[3].state, 'blocked');
    await advance();
    expect(m.progress[2].state, 'passed');
    expect(m.progress[3].attempts, 0);
    expect(m.state, 'failed');
    await expectLater(
      replanMissionAssignment(
        handle: handle,
        id: m.id,
        revision: m.revision,
        slot: 'review',
      ),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.code,
          'code',
          'MISSION_CONTRADICTION',
        ),
      ),
    );
    expect((await listMissions(handle: handle)).single.revision, m.revision);
    debugPrint('MISSION_REPLAN contradiction=denied unchanged=true');
    await expectLater(
      controlMission(
        handle: handle,
        id: m.id,
        revision: m.revision,
        action: 'accept',
      ),
      throwsA(isA<BridgeError>()),
    );
    await deleteMission(handle: handle, id: m.id, revision: m.revision);
    expect(await listMissions(handle: handle), isEmpty);
    debugPrint(
      'MISSION_FAILURE correctedOnce=true stopPropagation=true independentWork=true noFalseAcceptance=true',
    );
  });

  test('delayed dispatch stays dormant in background and pauses at an actual model boundary', () async {
    final handle = session();
    AgentAssignment item(String role, List<String> inputs) => AgentAssignment(
      slot: role,
      role: role,
      instruction: 'Return the single word Orange.',
      inputs: inputs,
      requiredText: 'Orange',
      forbiddenText: '',
      limit: 128,
      repairOnce: false,
    );
    final draft = await createMission(
      handle: handle,
      plan: MissionPlan(
        objective: 'Prepare a short verification ticket.',
        budget: 256,
        automatic: true,
        delaySeconds: 2,
        windowSeconds: 3600,
        assignments: [
          item('writer', []),
          item('editor', ['writer']),
        ],
      ),
    );
    final m = await approveMission(
      handle: handle,
      id: draft.id,
      revision: draft.revision,
      approval: draft.approval,
    );
    final driver = MissionDriver(handle);
    addTearDown(driver.dispose);
    final paused = Completer<Mission>();
    bool asked = false;
    driver.addListener(() {
      if (driver.running == m.id && !asked) {
        asked = true;
        driver.pauseAfterStep(m.id);
      }
      final update = driver.update;
      if (update != null && !paused.isCompleted) {
        paused.complete(update);
      }
    });
    driver.start();
    await driver.refresh();
    driver.didChangeAppLifecycleState(AppLifecycleState.paused);
    await Future<void>.delayed(const Duration(milliseconds: 2250));
    expect((await reload()).spent, 0);
    driver.didChangeAppLifecycleState(AppLifecycleState.resumed);
    driver.didChangeAppLifecycleState(AppLifecycleState.inactive);
    expect(driver.foreground, isTrue);
    final result = await paused.future.timeout(const Duration(seconds: 30));
    expect(result.state, 'paused');
    expect(result.progress.first.state, 'passed');
    expect(result.progress.last.attempts, 0);
    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect((await reload()).revision, result.revision);
    await deleteMission(handle: handle, id: m.id, revision: result.revision);
    debugPrint(
      'MISSION_TIMER backgroundDormant=true resumedOnce=true boundaryPause=true',
    );
  }, timeout: const Timeout(Duration(minutes: 1)));
}
