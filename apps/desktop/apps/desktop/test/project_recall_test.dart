import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_recall.dart';
import 'package:orange_desktop/src/rust/api/gateway.dart';
import 'package:orange_desktop/src/rust/api/memory.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import 'goal_memory_panel_test.dart' show project, selection;
import 'chat_gateway_test.dart' show Fixture;

class _Store implements RustLibApi {
  bool revoked = false;
  bool competing = false;
  int reads = 0;
  late final reply = Completer<TextReceipt>();
  final turns = <List<String>>[];

  @override
  Future<List<ProjectRecallHit>> crateApiMemoryRecallProjectMemoriesV2({
    required String handle,
    required ProjectRecallQuery query,
  }) async {
    expect(query.projectId, project.id);
    expect(query.projectRevision, project.revision);
    expect(query.selection.sessionToken, selection.sessionToken);
    reads++;
    if (revoked) return [];
    return [
      for (final n in [1, 2])
        ProjectRecallHit(
          purpose: competing ? 'language' : null,
          alternatives: competing ? 1 : null,
          target: GoalMemoryTarget(
            projectId: project.id,
            projectRevision: project.revision,
            goalId: 'goal-$n',
            goalRevision: 'v2',
            binding: 'link-$n',
          ),
          goalTitle: '任务$n',
          excerpt: MemoryExcerpt(
            entryId: 'entry-$n',
            version: '3',
            startByte: 7,
            text: '来源片段$n',
          ),
          pinned: n == 1,
          clipped: n == 2,
          receipt: '${query.question}-$n',
        ),
    ];
  }

  @override
  Future<TextReceipt> crateApiMemoryAskCodexWithRecall({
    required String handle,
    required String requestId,
    required String modelId,
    required String protocol,
    required ProjectRecallQuery query,
    required List<String> receipts,
  }) {
    turns.add(receipts);
    return reply.future;
  }

  @override
  dynamic noSuchMethod(Invocation i) =>
      throw StateError('unexpected ${i.memberName}');
}

void main() {
  late _Store store;
  late Fixture gateway;
  setUp(() {
    store = _Store();
    gateway = Fixture()..allowCodex = true;
    RustLib.initMock(api: store);
  });
  tearDown(RustLib.dispose);
  Future<void> open(WidgetTester t) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProjectRecallDialog(
            gateway: gateway,
            project: project,
            current: () => true,
            access: () => selection,
            model: 'local',
            protocol: 'chat_completions',
          ),
        ),
      ),
    );
    await t.enterText(find.byKey(const ValueKey('recall-question')), '周报');
    await t.pump(const Duration(milliseconds: 350));
    await t.pump();
    expect(store.reads, 1);
    expect(store.turns, isEmpty);
    expect(find.text('来源片段1'), findsOneWidget);
  }

  testWidgets('recall sends only reviewed selections and drops a late answer', (
    t,
  ) async {
    await open(t);
    await t.tap(find.byType(CheckboxListTile).first);
    await t.pump();
    await t.tap(find.byKey(const ValueKey('recall-ask')));
    await t.pump();
    expect(store.turns, [
      ['周报-2'],
    ]);
    store.revoked = true;
    store.reply.complete(
      const TextReceipt(
        route: TextRoute(
          id: 'test',
          location: 'managed',
          protocol: 'chat_completions',
          model: 'model',
          backend: 'llama.cpp',
          endpoint: 'private-ipc',
          identity: 'local',
          maxOutput: 512,
          needsApproval: false,
          permitsReferences: true,
        ),
        requestId: 'req',
        text: 'private answer',
        outputLimit: 256,
        elapsedMs: 1,
      ),
    );
    await t.pump();
    await t.pump();
    expect(store.reads, 3);
    expect(find.textContaining('授权已变化'), findsOneWidget);
    expect(find.textContaining('private answer'), findsNothing);
    expect(find.text('来源片段1'), findsNothing);
    expect(gateway.sent, 0);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets(
    'competing preferences start unselected and only the chosen one is used',
    (t) async {
      store.competing = true;
      await open(t);
      final rows = find.byType(CheckboxListTile);
      List<bool?> values() =>
          t.widgetList<CheckboxListTile>(rows).map((c) => c.value).toList();
      expect(values(), [false, false]);
      expect(find.textContaining('同类偏好有不同内容'), findsOneWidget);
      for (final row in [rows.first, rows.last]) {
        await t.ensureVisible(row);
        await t.pumpAndSettle();
        await t.tap(row);
        await t.pump();
      }
      expect(values(), [false, true]);
      await t.tap(find.byKey(const ValueKey('recall-ask')));
      await t.pump();
      expect(store.turns, [
        ['周报-2'],
      ]);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('editing and losing focus clear previews and pending lookups', (
    t,
  ) async {
    await open(t);
    await t.enterText(find.byKey(const ValueKey('recall-question')), '新问题');
    await t.pump();
    expect(find.text('来源片段1'), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump(const Duration(seconds: 3));
    expect(store.reads, 1);
    expect(find.text('新问题'), findsNothing);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpWidget(const SizedBox());
  });
}
