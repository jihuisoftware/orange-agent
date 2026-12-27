import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_reference.dart';
import 'package:orange_desktop/goal_memory_panel.dart';
import 'package:orange_desktop/src/rust/api/memory.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

const project = StudioProject(
  id: 'one',
  revision: 'current',
  title: 'A',
  pinned: false,
  locked: false,
  sessions: 2,
);
const selection = MemorySelection(
  scopeId: 'personal',
  sessionToken: 'new',
  sources: MemorySources(workspaceIds: [], memoryTokens: []),
);
const excerpt = MemoryExcerpt(
  entryId: 'm',
  version: '2',
  startByte: 7,
  text: '约束片段',
);

class Store implements RustLibApi {
  String? purpose;
  bool bound = false;
  bool allowed = true;
  int reads = 0;
  @override
  Future<List<GoalMemoryCard>> crateApiMemoryListGoalMemoryCardsV3({
    required String handle,
    required String projectId,
    required String projectRevision,
    required bool includeUnbound,
  }) async {
    expect(projectId, project.id);
    expect(projectRevision, project.revision);
    return [
      if (includeUnbound || bound)
        GoalMemoryCard(
          purpose: purpose,
          target: GoalMemoryTarget(
            projectId: project.id,
            projectRevision: project.revision,
            goalId: 'goal',
            goalRevision: '1',
            binding: bound ? 'link' : null,
          ),
          title: '周报',
          finished: 1,
          total: 3,
          uncertain: false,
          changed: false,
          pinned: false,
          expired: false,
          memoryVersion: bound ? '2' : null,
        ),
    ];
  }

  @override
  Future<String> crateApiMemoryBindGoalMemoryV3({
    required String handle,
    required GoalMemoryTarget target,
    required MemorySelection selection,
    required MemoryExcerpt excerpt,
    required bool confirmed,
    bool? pinned,
    String? expiresUnix,
    String? purpose,
  }) async {
    expect(confirmed, isTrue);
    expect(pinned, isTrue);
    expect(
      int.parse(expiresUnix!),
      greaterThan(DateTime.now().millisecondsSinceEpoch ~/ 1000),
    );
    expect(excerpt.startByte, 7);
    expect(target.goalId, 'goal');
    this.purpose = purpose;
    bound = true;
    return 'link';
  }

  @override
  Future<MemoryExcerpt> crateApiMemoryReadGoalMemory({
    required String handle,
    required GoalMemoryTarget target,
    required MemorySelection selection,
  }) async {
    reads++;
    if (!bound || !allowed) throw StateError('stale');
    expect(target.binding, 'link');
    return excerpt;
  }

  @override
  dynamic noSuchMethod(Invocation i) =>
      throw StateError('unexpected call ${i.memberName}');
}

void main() {
  late Store api;
  ChatReference? seen;
  setUp(() {
    api = Store();
    seen = null;
    RustLib.initMock(api: api);
  });
  tearDown(RustLib.dispose);
  Future<void> show(WidgetTester t) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: GoalMemoryPanel(
              handle: 'here',
              project: project,
              current: () => true,
              access: () => selection,
              source: () => ChatReference(
                '偏好',
                excerpt.text,
                () async => api.allowed,
                excerpt: excerpt,
              ),
              busy: false,
              attach: (ref) async {
                seen = ref;
              },
              changed: () async {},
            ),
          ),
        ),
      ),
    );
  }

  Future<void> tap(WidgetTester t, Finder f) async {
    await t.ensureVisible(f);
    await t.tap(f);
    await t.pumpAndSettle();
  }

  testWidgets(
    'bind only after preview, explicitly recall from another session',
    (t) async {
      await show(t);
      await tap(t, find.byKey(const ValueKey('task-memory-bind')));
      await tap(t, find.text('选择'));
      expect(find.text(excerpt.text), findsOneWidget);
      expect(api.bound, isFalse);
      await tap(t, find.byKey(const ValueKey('task-memory-purpose')));
      await tap(t, find.text('偏好 · 输出格式').last);
      await tap(t, find.text('在本项目的任务记忆中置顶'));
      await tap(t, find.text('7 天后到期'));
      await tap(t, find.text('确认绑定到此任务'));
      expect(api.bound, isTrue);
      expect(api.purpose, 'format');
      await t.pumpWidget(const SizedBox.shrink());
      await show(t);
      await tap(t, find.byKey(const ValueKey('task-memory-list')));
      expect(find.textContaining('偏好 · 输出格式'), findsOneWidget);
      expect(api.reads, 0);
      expect(seen, isNull);
      await tap(t, find.text('引用'));
      expect(seen!.text, excerpt.text);
      expect(await seen!.valid(), isTrue);
      api.allowed = false;
      expect(await seen!.valid(), isFalse);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  testWidgets('closing access clears a pending preview without saving', (
    t,
  ) async {
    await show(t);
    await tap(t, find.byKey(const ValueKey('task-memory-bind')));
    await tap(t, find.text('选择'));
    api.allowed = false;
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect(find.text(excerpt.text), findsNothing);
    expect(api.bound, isFalse);
  });
}
