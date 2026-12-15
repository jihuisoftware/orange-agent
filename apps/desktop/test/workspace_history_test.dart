import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/workspace_history.dart';

RunSummary row(
  String id, {
  String workspace = 'alpha',
  String phase = 'completed',
}) => RunSummary(
  runId: id,
  workspaceId: workspace,
  phase: phase,
  steps: 1,
  invocations: 1,
  active: true,
);
Future<void> open(
  WidgetTester tester,
  Future<RunPage> Function(String?) fetch, {
  Future<bool> Function()? allowed,
  ValueChanged<RunSummary>? onOpen,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () async {
              final chosen = await showModalBottomSheet<RunSummary>(
                context: context,
                isScrollControlled: true,
                builder: (c) => SizedBox(
                  height: 540,
                  child: WorkspaceHistory(
                    workspaceId: 'alpha',
                    fetch: fetch,
                    allowed: allowed ?? () async => true,
                    canOpen: true,
                  ),
                ),
              );
              if (chosen != null) onOpen?.call(chosen);
            },
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

void main() {
  testWidgets('filter and page beyond 100 with original cursor and summary', (
    t,
  ) async {
    final calls = <String?>[];
    RunSummary? selected;
    await open(t, (cursor) async {
      calls.add(cursor);
      if (cursor == '10') {
        return RunPage(runs: [row('older-101', phase: 'paused')]);
      }
      return RunPage(
        runs: List.generate(50, (i) => row('group-$cursor-$i')),
        nextCursor: cursor == null ? '60' : '10',
      );
    }, onOpen: (r) => selected = r);
    await t.enterText(find.byType(TextField), '已暂停');
    await t.pumpAndSettle();
    for (var i = 0; i < 2; i++) {
      await t.tap(find.text('加载更早记录'));
      await t.pumpAndSettle();
    }
    expect(calls, [null, '60', '10']);
    expect(find.text('已加载 101 条，匹配 1 条'), findsOneWidget);
    await t.enterText(find.byType(TextField), 'OLDER');
    await t.pumpAndSettle();
    await t.tap(find.text('older-101'));
    await t.pumpAndSettle();
    expect(selected?.phase, 'paused');
    expect(selected?.workspaceId, 'alpha');
  });
  for (final kind in ['foreign', 'cursor', 'duplicate', 'revoked']) {
    testWidgets('reject $kind without leaving stale summaries', (t) async {
      var granted = true;
      await open(t, (cursor) async {
        if (cursor == null) {
          return RunPage(runs: [row('prior')], nextCursor: '22');
        }
        if (kind == 'revoked') granted = false;
        return RunPage(
          runs: [
            row(
              kind == 'duplicate' ? 'prior' : 'late',
              workspace: kind == 'foreign' ? 'beta' : 'alpha',
            ),
          ],
          nextCursor: kind == 'cursor' ? '22' : null,
        );
      }, allowed: () async => granted);
      expect(find.text('prior'), findsOneWidget);
      await t.tap(find.text('加载更早记录'));
      await t.pumpAndSettle();
      expect(find.text('prior'), findsNothing);
      expect(find.text('late'), findsNothing);
      expect(find.textContaining('无法核对运行记录'), findsOneWidget);
    });
  }
  testWidgets('background drops an in-flight page until explicit refresh', (
    t,
  ) async {
    final pending = Completer<RunPage>();
    var reads = 0;
    await open(t, (_) async {
      reads++;
      if (reads == 1) return pending.future;
      return RunPage(runs: [row('new')]);
    });
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    pending.complete(RunPage(runs: [row('stale')]));
    await t.pumpAndSettle();
    expect(find.text('stale'), findsNothing);
    expect(reads, 1);
    await t.tap(find.byTooltip('刷新记录'));
    await t.pumpAndSettle();
    expect(find.text('new'), findsOneWidget);
  });
}
