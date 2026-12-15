import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/run_controls_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/thread_commands.dart';

import 'thread_transport_test.dart' show ThreadFixture, selected;

class ControlsFixture extends ThreadFixture implements RunControlCommands {
  PauseDecision? held;
  final pauseCalls = <String>[], changes = <String>[];
  bool loseReply = true, losePause = false;
  final queries = <String>[];
  @override
  Future<PauseDecision> pauseStatus(
    HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
  ) async {
    queries.add(id);
    return held ?? (id: id, state: 'resumed', reason: null);
  }

  ModelToolView toolSelection = (revision: '0', tools: {...readToolNames.keys});
  @override
  Future<PauseDecision?> activePause(
    HostWorkspaceRef scope,
    String thread,
    String run,
  ) async => held;
  @override
  Future<PauseDecision> pauseCommand(
    HostWorkspaceRef scope,
    String thread,
    String run,
    String id, {
    required bool resume,
  }) async {
    pauseCalls.add(id);
    if (!resume) {
      return held = (id: id, state: 'paused', reason: null);
    }
    if (held?.id == id) {
      held = null;
      if (losePause) throw StateError('lost pause receipt');
    }
    return (id: id, state: 'resumed', reason: null);
  }

  @override
  Future<ModelToolView> toolView(
    HostWorkspaceRef scope,
    String thread,
    String run,
  ) async => toolSelection;
  @override
  Future<ModelToolView> setToolView(
    HostWorkspaceRef scope,
    String thread,
    String run,
    String id,
    String expected,
    Set<String> selected,
  ) async {
    changes.add(id);
    expect(expected, '0');
    toolSelection = (revision: '1', tools: {...selected});
    if (loseReply) {
      loseReply = false;
      throw StateError('response lost');
    }
    return toolSelection;
  }

  @override
  Future<RunLimits> runLimits(
    HostWorkspaceRef scope,
    String thread,
    String run,
  ) async =>
      (steps: 1, maxSteps: 10, calls: 1, maxCalls: 4, deadline: '2000000000');
}

void main() {
  testWidgets(
    'continue addresses the recovered pause, and lost replies only read the original pause and current tool revision',
    (tester) async {
      final c = ControlsFixture()
        ..losePause = true
        ..held = (id: 'prior-pause', state: 'paused', reason: null);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              children: [
                RunControlsPanel(
                  commands: c,
                  scope: selected,
                  run: 'current',
                  phase: 'tools_pending',
                  knownThread: 'thread:a',
                  onReviewed: () async {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.tap(find.text('运行控制'));
      await tester.pumpAndSettle();
      expect(find.text('宿主已确认暂停。'), findsOneWidget);
      await tester.tap(find.text('解除当前暂停'));
      await tester.pumpAndSettle();
      expect(c.pauseCalls, ['prior-pause']);
      expect(find.text('解除当前暂停'), findsNothing);
      await tester.tap(find.text('核对运行控制'));
      await tester.pumpAndSettle();
      expect(c.queries, ['prior-pause']);
      expect(c.pauseCalls, ['prior-pause']);
      await tester.tap(find.widgetWithText(FilterChip, '读取文件'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('应用到下一步'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('核对运行控制'));
      await tester.pumpAndSettle();
      expect(c.changes, hasLength(1));
      expect(c.changes.single, startsWith('tools-'));
      expect(find.text('当前工具及修订号与请求一致。'), findsOneWidget);
      expect(c.toolSelection.tools, isNot(contains('read_file')));
      expect(find.text('下一步的读取工具 · 修订 1'), findsOneWidget);
    },
  );
}
