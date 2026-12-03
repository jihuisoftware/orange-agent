import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/local_summary_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/schedules.dart';

Future<Future<void> Function()> exerciseLocalSummaryWindow(
  WidgetTester tester,
  String handle,
  WorkspaceView grant,
  Future<void> Function() stopCurrent,
) async {
  final workspace = ScheduleWorkspace(
    workspaceId: grant.workspaceId,
    permissionVersion: grant.permissionVersion,
    sessionToken: grant.sessionToken!,
  );
  Future<void> waitFor(Finder view) async {
    final deadline = DateTime.now().add(const Duration(seconds: 150));
    while (view.evaluate().isEmpty && DateTime.now().isBefore(deadline)) {
      final errors = tester
          .widgetList<SelectableText>(find.byType(SelectableText))
          .map((w) => w.data)
          .whereType<String>()
          .where((s) => s.startsWith('调度状态：'));
      if (errors.isNotEmpty) {
        fail(errors.first);
      }
      await tester.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 150));
    }
    expect(view, findsOneWidget);
  }

  Future<void> tap(String label) async {
    final item = find.text(label);
    await waitFor(item);
    await tester.ensureVisible(item);
    await tester.tap(item);
    await tester.pump(const Duration(milliseconds: 250));
  }

  Future<LocalSkillChoice> skill() async =>
      (await listLocalSkills(handle: handle))
          .singleWhere((s) => s.skillId == 'orange.text-summary');
  var summary = await skill();
  if (!summary.enabled) {
    await setLocalSkillEnabled(
      handle: handle,
      skillId: summary.skillId,
      version: summary.version,
      digest: summary.digest,
      expectedRevision: summary.revision,
      enabled: true,
    );
    summary = await skill();
  }
  final model = await currentModelConnection(handle: handle);
  String? opened;
  Future<void> panel({bool connected = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: LocalSummaryPanel(
              handle: handle,
              workspace: grant,
              skill: summary,
              model: connected ? model : null,
              openRun: (id) async {
                opened = id;
              },
            ),
          ),
        ),
      ),
    );
    await tap('本地定时摘要');
  }

  await panel();
  await tap('新建每日摘要');
  await tester.enterText(
    find.widgetWithText(TextField, '要摘要的文本'),
    'Text for a local summary.',
  );
  await tester.pump();
  expect(
    tester
        .widget<FilledButton>(find.widgetWithText(FilledButton, '保存本机授权'))
        .onPressed,
    isNotNull,
  );
  await tap('保存本机授权');
  await waitFor(find.text('启用'));
  final saved = (await listLocalSummaries(
    handle: handle,
    workspace: workspace,
  )).single;
  expect(saved.activationId, isNull);
  await tap('撤销');
  await waitFor(find.text('新建每日摘要'));
  final stopDeadline = DateTime.now().add(const Duration(seconds: 10));
  while ((await listLocalSummaries(
        handle: handle,
        workspace: workspace,
      )).isNotEmpty &&
      DateTime.now().isBefore(stopDeadline)) {
    await tester.pump(const Duration(milliseconds: 100));
  }
  expect(
    await listLocalSummaries(handle: handle, workspace: workspace),
    isEmpty,
  );
  final now = DateTime.now().toUtc();
  final slot = DateTime.utc(
    now.year,
    now.month,
    now.day,
    now.hour,
    now.minute + (now.second < 40 ? 1 : 2),
  );
  const schedule = 'd756f36b-4381-49e7-8c72-292aa91fc415',
      id = '4ef94fd0-8899-4acf-b850-a992f224ba72';
  await grantDailySummary(
    handle: handle,
    workspace: workspace,
    request: DailySummaryRequest(
      scheduleId: schedule,
      grantId: id,
      instruction:
          'Summarize in one sentence: Orange trees need water and light.',
      timeZone: 'UTC',
      minuteOfDay: slot.hour * 60 + slot.minute,
      modelId: model.modelId,
      templateDigest: summary.digest,
      templateRevision: summary.revision,
    ),
  );
  await tap('刷新定时任务');
  await tap('启用');
  await waitFor(
    find.descendant(
      of: find.byKey(const ValueKey('local-summary-row-$schedule')),
      matching: find.textContaining('· 已启用'),
    ),
  );
  final active = (await listLocalSummaries(
    handle: handle,
    workspace: workspace,
  )).single;
  expect(active.activationId, isNotNull);
  expect(DateTime.now().toUtc().isBefore(slot), isTrue);
  // Recreate the actual panel after activation. It restores the IDs from Rust.
  await tester.pumpWidget(const SizedBox.shrink());
  await panel();
  await waitFor(find.text('查看结果'));
  await tap('查看结果');
  final run = await inspectRun(handle: handle, runId: opened!);
  expect(run.phase, 'completed');
  expect(run.steps, 1);
  expect(run.invocations, 1);
  expect(run.pending, isEmpty);
  expect(run.finalText, isNotEmpty);
  expect(DateTime.now().toUtc().isBefore(slot), isFalse);
  final again = await tickLocalSummary(
    handle: handle,
    workspace: workspace,
    scheduleId: schedule,
    grantId: id,
    activationId: active.activationId!,
  );
  expect(again.runId, isNull);
  expect(again.scheduledUtc, isNull);
  await stopCurrent();
  expect((await inspectModelService(handle: handle)).phase, 'stopped');
  final restored = (await listLocalSummaryReceipts(
    handle: handle,
    workspace: workspace,
  )).single.latest!;
  expect(restored.runId, opened);
  expect(restored.occurrenceId, matches(RegExp(r'^[0-9a-f]{64}$')));
  opened = null;
  await tester.pumpWidget(const SizedBox.shrink());
  await panel(connected: false);
  await tap('查看会话');
  expect(opened, restored.runId);
  final reopened = await inspectRun(handle: handle, runId: opened!);
  expect(reopened.invocations, 1);
  expect(reopened.finalText, run.finalText);
  debugPrint(
    'DESKTOP_SCHEDULE_RECEIPT restoredUtc=true sameRun=true readInvocations=1 modelStopped=true',
  );
  await tap('撤销');
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while ((await listLocalSummaries(
        handle: handle,
        workspace: workspace,
      )).isNotEmpty &&
      DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 150));
  }
  expect(
    await listLocalSummaries(handle: handle, workspace: workspace),
    isEmpty,
  );
  expect(
    (await listRuns(
      handle: handle,
      workspaceId: grant.workspaceId,
      limit: 100,
    )).runs.where((r) => r.runId.startsWith('auto-')).length,
    1,
  );
  await tester.pumpWidget(const SizedBox.shrink());
  debugPrint(
    'DESKTOP_LOCAL_SUMMARY realTimer=true committedCalls=1 restoredPanel=true withdrawn=true scheduledUtc=${slot.toIso8601String()}',
  );
  return () async {
    await expectLater(
      tickLocalSummary(
        handle: handle,
        workspace: workspace,
        scheduleId: schedule,
        grantId: id,
        activationId: active.activationId!,
      ),
      throwsA(
        isA<BridgeError>().having((e) => e.code, 'code', 'RUN_FORBIDDEN'),
      ),
    );
  };
}
