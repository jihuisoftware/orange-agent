import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/agent_panel.dart';
import 'package:orange_desktop/run_checkpoint_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

Future<({AgentRunView run, int approvals, String head})>
exerciseCheckpointPanel(
  WidgetTester tester,
  String handle,
  WorkspaceView grant,
  AgentRunView initial,
  String sentinel, {
  ModelConnectionView? connection,
}) async {
  final controller = AgentController(
    NativeAgentCommands(handle),
    serviceDirectory: () async =>
        throw StateError('Use the actual managed connection'),
  );
  controller.model = connection ?? await currentModelConnection(handle: handle);
  await controller.load(initial.runId);
  Future<void> until(bool Function() condition, String label) async {
    final deadline = DateTime.now().add(const Duration(seconds: 90));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Checkpoint UI timed out at $label, ${controller.error ?? ""}');
      }
      await tester.pump(const Duration(milliseconds: 60));
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  Future<void> tap(String text) async {
    final label = find.text(text);
    await until(() => label.evaluate().isNotEmpty, text);
    final buttons = find.ancestor(
      of: label.first,
      matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
    );
    final target = buttons.evaluate().isEmpty ? label.first : buttons.first;
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (true) {
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'Control $text is not reachable in viewport ${tester.view.physicalSize}; bounds ${tester.getRect(target)}',
        );
      }
      await Scrollable.ensureVisible(target.evaluate().single, alignment: 0.45);
      await tester.pump(const Duration(milliseconds: 120));
      final widget = tester.widget(target);
      if (target.hitTestable().evaluate().isNotEmpty &&
          (widget is! ButtonStyleButton || widget.onPressed != null)) {
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 30));
    }
    await tester.tap(target.hitTestable());
    await tester.pump();
  }

  Future<RunCheckpointView> capture({
    RunCheckpointView? parent,
    bool alreadyRead = false,
  }) async {
    if (!alreadyRead) await tap('重新核对检查点');
    await tap('保存当前检查点');
    final depth = 1 + int.parse(parent?.depth ?? '0');
    await until(
      () => find
          .byWidgetPredicate(
            (w) =>
                w is Text && (w.data?.startsWith('第 $depth 个检查点 ·') ?? false),
          )
          .evaluate()
          .isNotEmpty,
      'saved checkpoint depth',
    );
    final cp = await inspectRunCheckpoint(handle: handle, runId: initial.runId);
    expect(cp, isNotNull);
    await until(
      () => find.text('检查点 ${cp!.checkpointId}').evaluate().isNotEmpty,
      'saved receipt',
    );
    expect(cp!.parentCheckpointId, parent?.checkpointId);
    return cp;
  }

  try {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AgentPanel(controller: controller, workspaces: [grant]),
          ),
        ),
      ),
    );
    await tap('运行检查点');
    await until(
      () => find.text('此会话还没有保存检查点。').evaluate().isNotEmpty,
      'empty journal',
    );
    final first = await capture(alreadyRead: true);
    await tap('从此检查点推进一步');
    await until(
      () => !controller.busy && controller.view?.phase == 'tools_pending',
      'original model response',
    );
    final pending = await capture(parent: first);
    expect(pending.pendingApprovals, 1);
    expect(pending.recordedApprovals, 0);
    expect(find.text('从此检查点推进一步'), findsNothing);
    final unapproved = controller.view!;
    await expectLater(
      advanceRunFromCheckpoint(
        handle: handle,
        runId: unapproved.runId,
        checkpointId: pending.checkpointId,
        expectedRevision: unapproved.revision,
      ),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.code,
          'code',
          'TOOL_APPROVAL_REQUIRED',
        ),
      ),
    );
    final op = unapproved.pending.single;
    expect(op.toolName, 'read_file');
    final arguments = jsonDecode(op.argumentsJson) as Map<String, dynamic>;
    expect(arguments['path'], 'proof.txt');
    for (final field in arguments.entries.where(
      (entry) => entry.key != 'path',
    )) {
      expect({
        'start_byte',
        'start_line',
        'end_line',
        'max_bytes',
        'expected_sha256',
      }, contains(field.key));
      expect(field.value, isNull);
    }
    await approveTool(
      handle: handle,
      runId: unapproved.runId,
      operationId: op.operationId,
      expectedDigest: op.argumentDigest,
    );
    await controller.load(initial.runId);
    await tester.pump();
    // The parent panel may have been removed during the explicit authority reload.
    if (find.text('重新核对检查点').evaluate().isEmpty) await tap('运行检查点');
    final approved = await capture(parent: pending);
    expect(approved.recordedApprovals, 1);
    expect(approved.phase, pending.phase);
    await expectLater(
      advanceRunFromCheckpoint(
        handle: handle,
        runId: initial.runId,
        checkpointId: pending.checkpointId,
        expectedRevision: controller.view!.revision,
      ),
      throwsA(
        isA<BridgeError>().having(
          (e) => e.code,
          'code',
          'CHECKPOINT_HEAD_CHANGED',
        ),
      ),
    );
    await tap('从此检查点推进一步');
    await until(
      () => !controller.busy && controller.view?.phase == 'ready',
      'approved file read',
    );
    final read = await capture(parent: approved);
    await tap('从此检查点推进一步');
    await until(
      () => !controller.busy && controller.view?.phase == 'completed',
      'model final response',
    );
    final completed = await capture(parent: read);
    expect(completed.depth, '5');
    expect(controller.view!.steps, 3);
    expect(controller.view!.invocations, 2);
    expect(controller.view!.finalText, contains(sentinel));
    expect(find.text('从此检查点推进一步'), findsNothing);
    await tap('已保存的检查点记录');
    await until(
      () => find.text('本次查询上界 ${completed.checkpointId}').evaluate().isNotEmpty,
      'history anchor',
    );
    await tap('读取更早的检查点');
    final earlier = find.byKey(
      ValueKey('checkpoint-history-${pending.checkpointId}'),
    );
    await until(() => earlier.evaluate().isNotEmpty, 'older checkpoint row');
    await tap(pending.checkpointId);
    await until(
      () => find.text('原记录 ${pending.checkpointId}').evaluate().isNotEmpty,
      'older receipt',
    );
    expect(find.text('本次查询上界 ${completed.checkpointId}'), findsOneWidget);
    expect(find.text('从此检查点推进一步'), findsNothing);
    final restored = await readRunCheckpoint(
      handle: handle,
      runId: initial.runId,
      checkpointId: approved.checkpointId,
    );
    expect(restored?.resumeStatus, 'superseded');
    expect(restored?.recordedApprovals, 1);
    debugPrint(
      'CHECKPOINT_HISTORY_WINDOW anchoredPages=2 originalReceipt=true readOnly=true',
    );
    final report = jsonEncode({
      'depth': 5,
      'approvals': 1,
      'readOnce': true,
      'staleParentRejected': true,
    });
    final kind = connection == null
        ? 'DESKTOP_CHECKPOINT_MODEL'
        : 'DESKTOP_CHECKPOINT_PROTOCOL_PANEL';
    debugPrint('$kind $report');
    return (run: controller.view!, approvals: 1, head: completed.checkpointId);
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    controller.dispose();
  }
}

Future<void> exerciseForkWindow(
  WidgetTester tester,
  String handle,
  AgentRunView parent,
) async {
  final controller = AgentController(
    NativeAgentCommands(handle),
    serviceDirectory: () async =>
        throw StateError('No model connection is needed to allocate a fork'),
  );
  await controller.load(parent.runId);
  final page = await listRunCheckpoints(
    handle: handle,
    runId: parent.runId,
    limit: 5,
  );
  final prior = page.checkpoints.singleWhere((r) => r.depth == '2');
  final originalHead = page.anchorCheckpointId;
  Future<void> until(bool Function() test, String label) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (!test()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('Fork window timed out at $label, ${controller.error}');
      }
      await tester.pump(const Duration(milliseconds: 80));
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  Future<void> reveal(Finder finder) async {
    await until(() => finder.evaluate().isNotEmpty, 'visible control');
    await Scrollable.ensureVisible(finder.evaluate().single, alignment: 0.45);
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> tap(String label) async {
    final finder = find.text(label);
    await reveal(finder);
    await until(() => finder.hitTestable().evaluate().isNotEmpty, label);
    await tester.tap(finder);
    await tester.pump();
  }

  try {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: RunCheckpointPanel(controller: controller, run: parent),
          ),
        ),
      ),
    );
    await tap('运行检查点');
    await tap('创建分叉会话');
    final source = find.byKey(const ValueKey('fork-source')),
        instruction = find.byKey(const ValueKey('fork-instruction'));
    await reveal(source);
    await tester.enterText(source, prior.checkpointId);
    await reveal(instruction);
    await tester.enterText(
      instruction,
      'Read proof.txt only if approved separately.',
    );
    await tap('核对分叉来源和额度');
    await until(
      () => find
          .text('来源 ${prior.checkpointId} · 已核对的最新记录 $originalHead')
          .evaluate()
          .isNotEmpty,
      'reviewed immutable source',
    );
    expect(controller.view?.runId, parent.runId);
    expect(find.text('分叉深度 0/2 · 累计子会话 0/8 · 占用名额 0/4'), findsOneWidget);
    final beforeFamily = await inspectForkFamily(
      handle: handle,
      runId: parent.runId,
    );
    expect(
      find.text(
        '可分配 ${beforeFamily.remainingSteps} 步、${beforeFamily.remainingInvocations} 次模型调用',
      ),
      findsOneWidget,
    );
    await tap('划拨额度并创建');
    await tap('打开分叉会话');
    await until(
      () =>
          !controller.busy &&
          controller.view?.runId != null &&
          controller.view?.runId != parent.runId,
      'new child selection',
    );
    final child = controller.view!;
    expect(child.phase, 'ready');
    expect(child.steps, 0);
    expect(child.invocations, 0);
    expect(child.pending, isEmpty);
    final head = await inspectRunCheckpoint(
      handle: handle,
      runId: parent.runId,
    );
    expect(head?.checkpointId, originalHead);
    expect(head?.resumeStatus, 'stale');
    expect(
      (await inspectRun(handle: handle, runId: child.runId)).runId,
      child.runId,
    );
    final family = await inspectForkFamily(handle: handle, runId: child.runId);
    expect(
      [family.rootRunId, family.depth, family.children, family.occupied],
      [parent.runId, 1, 1, 1],
    );
    expect([family.remainingSteps, family.remainingInvocations], [4, 3]);
    debugPrint(
      'FORK_FAMILY_WINDOW reviewedDepth=2 lifetime=8 occupied=4 allocatedChild=1',
    );
    debugPrint(
      'CHECKPOINT_FORK_WINDOW historicalSource=true allocatedSteps=4 allocatedCalls=3 childReady=true modelCallsOnCreation=0',
    );
  } finally {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    controller.dispose();
  }
}
