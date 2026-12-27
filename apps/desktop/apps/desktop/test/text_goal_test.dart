import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/mission_export.dart';
import 'package:orange_desktop/src/rust/api/goals.dart' show GoalCheckpoint;
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/text_goal.dart';
import 'package:orange_desktop/text_goal_panel.dart';

class TestGateway extends ChatGateway {
  TestGateway() : super('test');
  String model = 'one';
  int sequence = 0;
  final calls = <ChatInput>[];
  final cancelled = <String>[];
  final waiting = Completer<String>();
  bool blockSecond = false;
  @override
  Future<ModelConnectionView> localModel() async => ModelConnectionView(
    modelId: model,
    displayName: 'test',
    contextTokens: 4096,
    verification: 'test',
  );
  @override
  Future<String> prepareLocal() async => 'id${++sequence}';
  @override
  Future<void> cancelLocal(String id) async {
    cancelled.add(id);
  }

  @override
  Future<String> local(String id, String model, ChatInput input) async {
    calls.add(input);
    if (blockSecond && calls.length == 2) return waiting.future;
    return calls.length == 1 ? 'first output' : 'final output';
  }
}

class ReceiptJournal extends GoalJournal {
  ReceiptJournal() : super('test');
  bool received = false;
  int reads = 0;
  @override
  Future<GoalCheckpoint> load(String id) async {
    reads++;
    return GoalCheckpoint(
      id: id,
      revision: received ? 'late' : 'original',
      objective: 'write',
      proposal: 'draft\nreview',
      criterion: 'OK',
      steps: const ['draft', 'review'],
      outputs: ['first', if (received) 'OK'],
      pending: received ? null : 'original-request',
      modelId: 'one',
      accepted: false,
    );
  }
}

void main() {
  testWidgets(
    'only the accepted final step can leave a current goal and an expired destination is discarded',
    (t) async {
      GoalCheckpoint item({bool accepted = true, String text = 'final'}) =>
          GoalCheckpoint(
            id: 'g',
            revision: 'shown',
            objective: 'private',
            criterion: '',
            proposal: 'steps',
            steps: const ['write', 'review'],
            outputs: ['draft', text],
            accepted: accepted,
          );
      final calls = <String>[];
      var revoke = false;
      const channel = MethodChannel('orange_agent/platform');
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
        call,
      ) async {
        calls.add(call.method);
        if (call.method == 'chooseMissionDestination') return 'selected';
        expect((call.arguments as Map)['token'], 'selected');
        if (call.method == 'savePersonalAttachment') {
          expect(
            utf8.decode((call.arguments as Map)['content'] as Uint8List),
            'final',
          );
          return true;
        }
        expect(call.method, 'discardPersonalAttachmentDestination');
        return null;
      });
      addTearDown(
        () => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          channel,
          null,
        ),
      );
      Future<FinalExport> save(GoalCheckpoint g) {
        var reads = 0;
        return FinalExport.saveGoal(
          shown: g,
          extension: 'docx',
          current: () => true,
          reload: () async => ++reads > 1 && revoke ? item(accepted: false) : g,
        );
      }

      expect(await save(item(accepted: false)), FinalExport.stale);
      expect(calls, isEmpty);
      expect(await save(item()), FinalExport.saved);
      revoke = true;
      expect(await save(item()), FinalExport.stale);
      expect(calls, [
        'chooseMissionDestination',
        'savePersonalAttachment',
        'chooseMissionDestination',
        'discardPersonalAttachmentDestination',
      ]);
    },
  );
  test('an unresolved step reads its own receipt without allocating a second request', () async {
    final journal = ReceiptJournal();
    final api = TestGateway();
    final goal = TextGoal(api, journal: journal);
    addTearDown(goal.dispose);
    await goal.reopen('goal');
    expect(goal.uncertain, isTrue);
    await goal.run();
    expect(journal.reads, 2);
    expect(goal.outputs, ['first']);
    expect(goal.savedRevision, 'original');
    journal.received = true;
    await goal.checkOriginal();
    expect(journal.reads, 3);
    expect(api.sequence, 0);
    expect(api.calls, isEmpty);
    expect(goal.phase, GoalPhase.check);
    expect(goal.outputs, ['first', 'OK']);
    expect(goal.verified, isTrue);
  });
  test('plan is inert and a failed keyword check cannot be accepted', () async {
    final api = TestGateway();
    final g = TextGoal(api);
    addTearDown(g.dispose);
    await g.plan('goal', 'must appear');
    expect(api.calls, hasLength(1));
    expect(g.phase, GoalPhase.review);
    expect(g.outputs, isEmpty);
    await g.run('1. draft\n2. revise');
    expect(api.calls, hasLength(3));
    expect(g.verified, isFalse);
    g.accept();
    expect(g.phase, GoalPhase.check);
    await g.run('again');
    expect(api.calls, hasLength(3));
  });
  test(
    'resume never repeats completed steps and ignores stale completions',
    () async {
      final api = TestGateway()..blockSecond = true;
      final g = TextGoal(api);
      addTearDown(g.dispose);
      await g.plan('goal', 'final', manual: true);
      final running = g.run('outline\nwrite');
      await Future<void>.delayed(Duration.zero);
      expect(api.calls, hasLength(2));
      expect(api.calls.last.question, contains('first output'));
      g.pause();
      expect(api.cancelled, ['id2']);
      api.waiting.complete('stale');
      await running;
      expect(g.phase, GoalPhase.paused);
      expect(g.outputs, ['first output']);
      await g.run();
      expect(api.calls, hasLength(3));
      expect(api.calls.last.question, api.calls[1].question);
      expect(g.outputs, ['first output', 'final output']);
      g.accept();
      expect(g.phase, GoalPhase.accepted);
    },
  );
  test('model changes and invalid plans block dispatch', () async {
    final api = TestGateway();
    final g = TextGoal(api);
    addTearDown(g.dispose);
    await g.plan('goal', '');
    for (final p in ['', 'a\na', 'a\nb\nc\nd\ne\nf', '超' * 141]) {
      await g.run(p);
      expect(g.phase, GoalPhase.review);
    }
    api.model = 'another';
    await g.run('new step');
    expect(g.phase, GoalPhase.paused);
    expect(api.calls, hasLength(1));
  });
  testWidgets('manual goal requires explicit approval and final review', (
    t,
  ) async {
    final api = TestGateway();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: TextGoalPanel(gateway: api)),
        ),
      ),
    );
    await t.enterText(find.byType(TextField).first, 'Write greeting');
    await t.tap(find.text('自己写步骤'));
    await t.pumpAndSettle();
    await t.enterText(find.byType(TextField), 'draft\nrevise');
    expect(api.calls, isEmpty);
    await t.tap(find.text('批准并依次执行'));
    await t.pumpAndSettle();
    expect(find.text('已确认完成'), findsNothing);
    await t.tap(find.text('确认结果符合目标'));
    await t.pumpAndSettle();
    expect(find.text('已确认完成'), findsOneWidget);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    expect(find.text('final output'), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  });
}
