import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/checkpoint_history_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';

RunCheckpointView _row(String id, int depth) => RunCheckpointView(
  runId: 'run',
  checkpointId: id,
  depth: '$depth',
  eventWatermark: '$depth',
  phase: 'ready',
  resumeStatus: 'historical',
  pendingQuestion: false,
  pendingApprovals: 0,
  recordedApprovals: 0,
);

class _History implements CheckpointHistoryCommands {
  static const cursor = CheckpointHistoryCursorView(
    runId: 'run',
    anchorId: 'c',
    anchorHash: 'digest-c',
    beforeId: 'b',
    beforeHash: 'digest-b',
  );
  bool appended = false, revoked = false;
  Completer<RunCheckpointView?>? delayed;
  final List<CheckpointHistoryCursorView?> queries = [];
  @override
  Future<CheckpointHistoryPageView> checkpointHistory(
    String run,
    int limit,
    CheckpointHistoryCursorView? c,
  ) async {
    if (revoked) {
      throw const BridgeError(
        code: 'CHECKPOINT_ACCESS_REVOKED',
        correlationId: 'fixture',
      );
    }
    queries.add(c);
    if (c != null) {
      expect(c, cursor);
      return CheckpointHistoryPageView(
        runId: run,
        anchorCheckpointId: 'c',
        checkpoints: [_row('a', 1)],
      );
    }
    return CheckpointHistoryPageView(
      runId: run,
      anchorCheckpointId: appended ? 'd' : 'c',
      checkpoints: [if (appended) _row('d', 4), _row('c', 3), _row('b', 2)],
      nextCursor: cursor,
    );
  }

  @override
  Future<RunCheckpointView?> readCheckpointReceipt(
    String run,
    String id,
  ) async {
    if (revoked) {
      throw const BridgeError(
        code: 'CHECKPOINT_ACCESS_REVOKED',
        correlationId: 'fixture',
      );
    }
    return delayed != null
        ? await delayed!.future
        : id == 'a'
        ? _row('a', 1)
        : null;
  }
}

void main() {
  testWidgets(
    'older page stays anchored, original lookup is read only, and revocation clears displayed rows',
    (tester) async {
      final api = _History();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: CheckpointHistoryPanel(
                commands: api,
                runId: 'run',
                revision: 'v1',
                disabled: false,
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String text) async {
        final f = find.text(text);
        await tester.ensureVisible(f);
        await tester.tap(f);
        await tester.pumpAndSettle();
      }

      await tap('已保存的检查点记录');
      expect(find.text('本次查询上界 c'), findsOneWidget);
      api.appended = true;
      await tap('读取更早的检查点');
      expect(find.text('本次查询上界 c'), findsOneWidget);
      expect(api.queries, [null, _History.cursor]);
      await tap('a');
      expect(find.text('原记录 a'), findsOneWidget);
      expect(find.text('从此检查点推进一步'), findsNothing);
      await tap('从最新记录查询');
      expect(find.text('本次查询上界 d'), findsOneWidget);
      expect(find.text('原记录 a'), findsNothing);
      await tester.enterText(find.byType(TextField), 'missing');
      await tester.pump();
      await tap('核对指定回执');
      expect(find.text('此会话未找到该编号。'), findsOneWidget);
      api.revoked = true;
      await tap('从最新记录查询');
      expect(find.text('本次查询上界 d'), findsNothing);
      expect(find.byKey(const ValueKey('checkpoint-history-c')), findsNothing);
    },
  );

  testWidgets(
    'a late lookup cannot expose a previous Run after the selection changes',
    (tester) async {
      final api = _History();
      Widget panel(String run) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CheckpointHistoryPanel(
              commands: api,
              runId: run,
              revision: 'v1',
              disabled: false,
            ),
          ),
        ),
      );
      await tester.pumpWidget(panel('run'));
      await tester.tap(find.text('已保存的检查点记录'));
      await tester.pumpAndSettle();
      api.delayed = Completer<RunCheckpointView?>();
      await tester.tap(find.text('c'));
      await tester.pump();
      await tester.pumpWidget(panel('another'));
      api.delayed!.complete(_row('private-old-id', 3));
      await tester.pumpAndSettle();
      expect(find.text('原记录 private-old-id'), findsNothing);
      expect(find.text('本次查询上界 c'), findsNothing);
    },
  );
}
