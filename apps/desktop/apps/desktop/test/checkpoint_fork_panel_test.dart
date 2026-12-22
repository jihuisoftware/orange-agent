import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/checkpoint_fork_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

import 'run_checkpoint_panel_test.dart' show CheckpointTransport;

class _ForkCommands extends CheckpointTransport
    implements CheckpointHistoryCommands, ForkRunCommands {
  final submissions = <ForkRunRequest>[];
  String headId = 'head';
  bool revoke = false;
  RunCheckpointView record(String run, String id) => RunCheckpointView(
    runId: run,
    checkpointId: id,
    depth: '2',
    eventWatermark: '4',
    phase: 'ready',
    pendingApprovals: 0,
    recordedApprovals: 0,
    pendingQuestion: false,
    resumeStatus: 'superseded',
  );
  int occupied = 0;
  @override
  Future<ForkFamilyView> inspectFamily(String run) async => ForkFamilyView(
    runId: run,
    rootRunId: run,
    depth: 0,
    children: occupied,
    occupied: occupied,
    maximumDepth: 2,
    maximumChildren: 8,
    maximumOccupied: 4,
    remainingSteps: 20,
    remainingInvocations: 12,
    quarantined: false,
  );
  @override
  Future<RunCheckpointView?> inspectCheckpoint(String run) async =>
      record(run, headId);
  @override
  Future<RunCheckpointView?> readCheckpointReceipt(
    String run,
    String id,
  ) async => id == 'missing' ? null : record(run, id);
  @override
  Future<CheckpointHistoryPageView> checkpointHistory(
    String run,
    int limit,
    CheckpointHistoryCursorView? cursor,
  ) => throw UnsupportedError('Unused');
  @override
  Future<AgentRunView> createFork(ForkRunRequest request) async {
    submissions.add(request);
    if (revoke) {
      throw const BridgeError(
        code: 'WORKSPACE_SESSION_ACCESS_REQUIRED',
        correlationId: 'denied',
      );
    }
    if (submissions.length == 1) {
      throw StateError('Lost reply');
    }
    return AgentRunView(
      runId: request.childRunId,
      workspaceId: 'fixture-workspace',
      modelId: 'fixture-model',
      phase: 'ready',
      revision: 'new',
      steps: 0,
      invocations: 0,
      pending: [],
    );
  }
}

void main() {
  Future<void> mount(WidgetTester t, _ForkCommands api) async {
    final controller = AgentController(
      api,
      serviceDirectory: () async => 'fixture',
    );
    addTearDown(controller.dispose);
    controller.view = api.state('completed');
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CheckpointForkPanel(
              controller: controller,
              run: controller.view!,
              disabled: false,
            ),
          ),
        ),
      ),
    );
    await t.tap(find.text('创建分叉会话'));
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String label) async {
    final target = find.text(label);
    await t.ensureVisible(target);
    await t.tap(target);
    await t.pumpAndSettle();
  }

  Future<void> type(WidgetTester t, String key, String value) async {
    final field = find.byKey(ValueKey('fork-$key'));
    await t.ensureVisible(field);
    await t.enterText(field, value);
    await t.pump();
  }

  testWidgets(
    'a lost fork response reuses every reviewed field without advancing the child',
    (t) async {
      final api = _ForkCommands();
      await mount(t, api);
      await type(t, 'source', 'older');
      await type(t, 'instruction', 'new task');
      await tap(t, '核对分叉来源和额度');
      expect(api.submissions, isEmpty);
      await tap(t, '划拨额度并创建');
      final parent = t.widget<CheckpointForkPanel>(
        find.byType(CheckpointForkPanel),
      );
      await t.pumpWidget(const SizedBox.shrink());
      api.headId = 'new-head';
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CheckpointForkPanel(
                controller: parent.controller,
                run: parent.run,
                disabled: false,
              ),
            ),
          ),
        ),
      );
      await tap(t, '创建分叉会话');
      await tap(t, '核对原分叉请求');
      expect(api.submissions.length, 2);
      expect(api.submissions.last, api.submissions.first);
      final r = api.submissions.first;
      expect(r.reviewedHeadId, 'head');
      expect(r.sourceCheckpointId, 'older');
      expect(r.instruction, 'new task');
      expect(find.text('已创建分叉会话 ${r.childRunId}'), findsOneWidget);
      expect(api.events, isEmpty);
    },
  );
  testWidgets(
    'missing sources, out-of-range budgets and revocation leave no open child',
    (t) async {
      final api = _ForkCommands()..revoke = true;
      await mount(t, api);
      await type(t, 'instruction', 'private request');
      await type(t, 'steps', '51');
      await tap(t, '核对分叉来源和额度');
      expect(find.text('划拨额度并创建'), findsNothing);
      await type(t, 'steps', '4');
      await type(t, 'source', 'missing');
      await tap(t, '核对分叉来源和额度');
      expect(find.text('此会话没有对应的来源检查点。'), findsOneWidget);
      await type(t, 'source', 'old');
      await tap(t, '核对分叉来源和额度');
      await tap(t, '划拨额度并创建');
      expect(find.text('打开分叉会话'), findsNothing);
      expect(find.text('private request'), findsNothing);
      expect(find.text('核对原分叉请求'), findsNothing);
      expect(api.submissions.length, 1);
    },
  );
  testWidgets(
    'a full tree displays its actual capacity and never offers a new allocation',
    (t) async {
      final api = _ForkCommands()..occupied = 4;
      await mount(t, api);
      await type(t, 'instruction', 'new child');
      await tap(t, '核对分叉来源和额度');
      expect(find.text('分叉深度 0/2 · 累计子会话 4/8 · 占用名额 4/4'), findsOneWidget);
      expect(find.text('划拨额度并创建'), findsNothing);
      expect(api.submissions, isEmpty);
    },
  );
}
