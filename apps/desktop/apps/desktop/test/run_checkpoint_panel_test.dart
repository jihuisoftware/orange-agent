import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/run_checkpoint_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

import 'agent_panel_test.dart' show FixtureCommands;

class CheckpointTransport extends FixtureCommands
    implements CheckpointAgentCommands {
  RunCheckpointView? head;
  final List<String> savedKeys = [];
  final List<(String?, String)> saveBindings = [];
  int checkedSteps = 0;
  bool loseFirst = false;
  @override
  Future<RunCheckpointView?> inspectCheckpoint(String run) async => head;
  @override
  Future<RunCheckpointView> saveCheckpoint(
    String run,
    String key,
    String? parent,
    String revision,
  ) async {
    savedKeys.add(key);
    saveBindings.add((parent, revision));
    head = RunCheckpointView(
      runId: run,
      checkpointId: key,
      parentCheckpointId: parent,
      depth: '1',
      eventWatermark: '14',
      phase: 'ready',
      pendingApprovals: 0,
      recordedApprovals: 0,
      pendingQuestion: false,
      resumeStatus: 'current',
    );
    if (loseFirst) {
      loseFirst = false;
      throw StateError('Lost receipt');
    }
    return head!;
  }

  @override
  Future<AgentRunView> advanceCheckpoint(
    String run,
    String checkpoint,
    String revision,
  ) async {
    expect(checkpoint, head!.checkpointId);
    checkedSteps++;
    return state('completed', steps: 1);
  }
}

void main() {
  testWidgets(
    'recovers a lost save with the original key and advances only the selected checkpoint',
    (tester) async {
      final transport = CheckpointTransport()..loseFirst = true;
      final controller = AgentController(
        transport,
        serviceDirectory: () async => 'fixture',
      );
      controller.view = transport.state('ready');
      controller.model = await transport.connect('fixture');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RunCheckpointPanel(
              controller: controller,
              run: controller.view!,
            ),
          ),
        ),
      );
      await tester.tap(find.text('运行检查点'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存当前检查点'));
      await tester.pumpAndSettle();
      expect(transport.savedKeys.length, 1);
      await tester.tap(find.text('核对原保存请求'));
      await tester.pumpAndSettle();
      expect(transport.savedKeys, [
        transport.savedKeys.first,
        transport.savedKeys.first,
      ]);
      await tester.tap(find.text('从此检查点推进一步'));
      await tester.pumpAndSettle();
      expect(transport.checkedSteps, 1);
      expect(controller.view!.phase, 'completed');
      expect(transport.events, isNot(contains('advance')));
      controller.dispose();
    },
  );
  testWidgets(
    'preserves the original save binding when the Run revision changes',
    (tester) async {
      final transport = CheckpointTransport()..loseFirst = true;
      final controller = AgentController(
        transport,
        serviceDirectory: () async => 'fixture',
      );
      addTearDown(controller.dispose);
      Future<void> show(int steps) async {
        final run = controller.view = transport.state('ready', steps: steps);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: RunCheckpointPanel(controller: controller, run: run),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(0);
      final originalRevision = controller.view!.revision;
      await tester.tap(find.text('运行检查点'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存当前检查点'));
      await tester.pumpAndSettle();
      final originalKey = transport.savedKeys.single;
      await show(1);
      expect(controller.view!.revision, isNot(originalRevision));
      await tester.tap(find.text('核对原保存请求'));
      await tester.pumpAndSettle();
      expect(transport.savedKeys, [originalKey, originalKey]);
      expect(transport.saveBindings, [
        (null, originalRevision),
        (null, originalRevision),
      ]);
      expect(transport.checkedSteps, 0);
    },
  );
  test('pending authorization, stale head, wrong Run or missing model prevent checked advance', () async {
    final transport = CheckpointTransport();
    final controller = AgentController(
      transport,
      serviceDirectory: () async => 'fixture',
    );
    controller.view = transport.state('tools_pending');
    final run = controller.view!.runId;
    RunCheckpointView cp(String id, String status, int recorded) =>
        RunCheckpointView(
          runId: id,
          checkpointId: 'saved',
          depth: '2',
          eventWatermark: '3',
          phase: 'tools_pending',
          pendingApprovals: 1,
          recordedApprovals: recorded,
          pendingQuestion: false,
          resumeStatus: status,
        );
    expect(controller.canResumeCheckpoint(cp(run, 'current', 1)), isFalse);
    controller.model = await transport.connect('fixture');
    for (final blocked in [
      cp(run, 'stale', 1),
      cp(run, 'superseded', 1),
      cp(run, 'unresolved', 1),
      cp('another', 'current', 1),
      cp(run, 'current', 0),
    ]) {
      await controller.advanceFromReviewedCheckpoint(blocked);
    }
    expect(transport.checkedSteps, 0);
    controller.dispose();
  });
}
