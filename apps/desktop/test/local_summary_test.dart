import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/local_summary_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/schedules.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

LocalSummaryRow row(String id, {String? activation}) => LocalSummaryRow(
  scheduleId: 'schedule-$id',
  grantId: id,
  activationId: activation,
  timeZone: 'UTC',
  weekdays: Uint8List.fromList([1, 2, 3, 4, 5, 6, 7]),
  firstMinute: 540,
  lastMinute: 540,
  intervalMinutes: 15,
  expiresUnix: '2000000000',
  modelId: 'model',
);

class SchedulePeer implements RustLibApi {
  List<LocalSummaryRow> rows = [];
  final receipts = <String, LocalSummaryReceipt>{};
  final calls = <String>[], grants = <DailySummaryRequest>[];
  @override
  Future<List<LocalSummaryEntry>> crateApiSchedulesListLocalSummaryReceipts({
    required String handle,
    required ScheduleWorkspace workspace,
  }) async {
    expect(workspace.sessionToken, 'token');
    return rows
        .map((r) => LocalSummaryEntry(summary: r, latest: receipts[r.grantId]))
        .toList();
  }

  @override
  Future<void> crateApiSchedulesGrantDailySummary({
    required String handle,
    required ScheduleWorkspace workspace,
    required DailySummaryRequest request,
  }) async {
    grants.add(request);
    rows = [row(request.grantId)];
    throw const BridgeError(code: 'LOST_RECEIPT', correlationId: 'test');
  }

  @override
  Future<LocalSummaryTick> crateApiSchedulesTickLocalSummary({
    required String handle,
    required ScheduleWorkspace workspace,
    required String scheduleId,
    required String grantId,
    required String activationId,
  }) async {
    calls.add(grantId);
    if (grantId == 'first') {
      throw const BridgeError(
        code: 'RUN_SOURCE_UNAVAILABLE',
        correlationId: 'test',
      );
    }
    return const LocalSummaryTick(
      runId: 'completed-run',
      phase: 'completed',
      reconciliationRequired: false,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('unexpected command ${invocation.memberName}');
}

void main() {
  Future<void> show(
    WidgetTester tester,
    SchedulePeer peer, {
    bool connected = true,
  }) async {
    RustLib.initMock(api: peer);
    addTearDown(RustLib.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: LocalSummaryPanel(
              handle: 'handle',
              workspace: const WorkspaceView(
                workspaceId: 'workspace',
                displayPath: '/test',
                permissionVersion: '1',
                permissionActive: true,
                sessionAccess: true,
                sessionToken: 'token',
              ),
              skill: const LocalSkillChoice(
                skillId: 'orange.text-summary',
                version: '1',
                digest: 'digest',
                scenario: 'summary',
                displayName: 'Summary',
                instruction: '',
                tools: [],
                enabled: true,
                revision: '2',
              ),
              model: connected
                  ? const ModelConnectionView(
                      modelId: 'model',
                      displayName: 'Model',
                      contextTokens: 4096,
                      verification: 'test',
                    )
                  : null,
              openRun: (id) async {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地定时摘要'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'lost grant acknowledgement recovers one inactive row without activation or repeated saves',
    (tester) async {
      final peer = SchedulePeer();
      await show(tester, peer);
      await tester.tap(find.text('新建每日摘要'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextField, '要摘要的文本'),
        'Task input',
      );
      await tester.pump();
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '保存本机授权'))
            .onPressed,
        isNotNull,
      );
      await tester.ensureVisible(find.text('保存本机授权'));
      await tester.tap(find.text('保存本机授权'));
      await tester.pumpAndSettle();
      expect(peer.grants.length, 1);
      expect(find.text('启用'), findsOneWidget);
      expect(find.textContaining('LOST_RECEIPT'), findsNothing);
      await tester.pump(const Duration(seconds: 11));
      expect(peer.calls, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'one inaccessible schedule cannot starve another and inactive windows stop polling',
    (tester) async {
      final peer = SchedulePeer()
        ..rows = [row('first', activation: 'a'), row('next', activation: 'b')];
      await show(tester, peer);
      await tester.pump(const Duration(seconds: 11));
      await tester.pumpAndSettle();
      expect(peer.calls, ['first', 'next']);
      expect(find.text('查看结果'), findsOneWidget);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(seconds: 11));
      expect(peer.calls, ['first', 'next']);
      expect(find.text('查看结果'), findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets(
    'an offline workspace restores a retained occurrence without a tick or disclosure of prompt text',
    (tester) async {
      const receipt = LocalSummaryReceipt(
        occurrenceId: 'record',
        scheduledUtc: '2026-01-20T09:00:00Z',
        runId: 'old-summary',
      );
      final peer = SchedulePeer()..rows = [row('prior', activation: 'active')];
      peer.receipts['prior'] = receipt;
      await show(tester, peer, connected: false);
      expect(find.textContaining('2026-01-20T09:00:00Z'), findsOneWidget);
      expect(find.text('查看会话'), findsOneWidget);
      await tester.pump(const Duration(seconds: 15));
      expect(peer.calls, isEmpty);
      peer.rows = [];
      await tester.tap(find.text('刷新定时任务'));
      await tester.pumpAndSettle();
      expect(find.text('查看会话'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
