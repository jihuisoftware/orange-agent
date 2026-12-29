import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart'
    show MissionSummary;
import 'package:orange_desktop/src/rust/api/goals.dart' show GoalSummary;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/recovery_index.dart';
import 'package:orange_desktop/personal_task.dart';

const draft = SessionRecovery(
  head: SessionHead(
    id: 'session',
    projectId: 'p',
    revision: 'one',
    title: '保留草稿',
    pinned: false,
    archived: false,
    updatedUnix: '10',
    turnCount: 1,
    hasDraft: true,
    unconfirmed: false,
  ),
  state: 'draft',
  device: false,
);

class Journal implements RustLibApi {
  List<ToolRecovery> tools = const [];
  bool changed = false;
  bool locked = false;
  int reads = 0;
  @override
  Future<StudioRecovery> crateApiStudioStudioTaskRecovery({
    required String handle,
    required String projectId,
    required String revision,
  }) async {
    reads++;
    expect(projectId, 'p');
    expect(revision, 'r');
    if (locked) throw StateError('revoked');
    return StudioRecovery(
      sessions: const [draft],
      tools: tools,
      goals: const [],
      missions: const [],
      runs: const [
        RunSummary(
          runId: 'run',
          workspaceId: 'w',
          phase: 'recovery_required',
          steps: 2,
          invocations: 1,
          active: true,
        ),
      ],
      batch: RepairProgress(
        revision: changed ? 'b' : 'a',
        total: 2,
        completed: changed ? 2 : 1,
        used: 2,
        budget: 4,
        uncertain: !changed,
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation i) =>
      throw StateError('unexpected dispatch ${i.memberName}');
}

void main() {
  test('receipts outrank expiry, budget and failed delivery; completed work remains reviewable', () {
    MissionContinuation decision(
      String state, {
      int spent = 128,
      String? issue,
      int now = 100,
    }) => MissionContinuation(
      MissionSummary(
        id: 'm',
        revision: 'r',
        title: 'one',
        budget: 256,
        spent: spent,
        ready: 1,
        waiting: 0,
        blocked: 0,
        state: state,
        completed: 1,
        total: 2,
        automatic: true,
        startUnix: '90',
        expiresUnix: '120',
        issue: issue,
      ),
      at: now,
    );
    expect(
      decision('uncertain', spent: 256, now: 121).stage,
      TaskStage.uncertain,
    );
    expect(decision('active', now: 121).stage, TaskStage.blocked);
    expect(decision('active', issue: 'budget').stage, TaskStage.blocked);
    expect(decision('active', spent: 256).stage, TaskStage.blocked);
    expect(decision('active').remaining, 128);
    expect(decision('review', spent: 256, now: 121).stage, TaskStage.review);
    const lost = GoalSummary(
      id: 'g',
      revision: 'r',
      title: 'draft',
      total: 2,
      completed: 1,
      uncertain: true,
      accepted: false,
      deliveryState: 'failed',
      updatedUnix: '90',
    );
    expect(PersonalTask.goal(lost).stage, TaskStage.uncertain);
    expect(goalContinuation(lost), contains('不重发'));
  });

  testWidgets(
    'an independent job stays bound to the original session and status',
    (t) async {
      final tag = 'abcd' * 16;
      ToolRecovery link(String state) => ToolRecovery(
        kind: 'service',
        head: draft.head,
        state: state,
        id: tag,
        completed: 0,
        total: 1,
      );
      final api = Journal()..tools = [link('unconfirmed')];
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final opened = <ToolRecovery>[];
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RecoveryIndex(
                handle: 'h',
                project: const StudioProject(
                  id: 'p',
                  revision: 'r',
                  title: 'current',
                  pinned: false,
                  locked: false,
                  sessions: 1,
                ),
                current: () => true,
                tool: opened.add,
              ),
            ),
          ),
        ),
      );
      await t.tap(find.byKey(const ValueKey('resume-index')));
      await t.pumpAndSettle();
      expect(find.textContaining('D-abcdabcdab'), findsOneWidget);
      expect(find.textContaining(tag), findsNothing);
      final entry = find.text('独立后台 · 保留草稿');
      api.tools = [link('review')];
      await t.tap(entry);
      await t.pumpAndSettle();
      expect(opened, isEmpty);
      expect(find.textContaining('重新批准'), findsOneWidget);
      await t.ensureVisible(entry);
      await t.tap(entry);
      await t.pumpAndSettle();
      expect(opened, [link('review')]);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
  test(
    'same queue reservation, isolated source scopes, unknown stays unresolved',
    () {
      final job = PersonalTask.queue(
        const StudioJob(
          codex: false,
          id: 'reservation',
          session: 'session',
          project: 'p',
          title: 'title',
          phase: 'paused',
          issue: 'APPROVAL_EXPIRED',
          priority: false,
          model: 'x',
          device: false,
          ordinal: 1,
          outputLimit: 256,
        ),
      );
      final row = PersonalTask.session(
        SessionRecovery(
          head: draft.head,
          state: 'review',
          jobId: 'reservation',
          device: false,
        ),
      );
      expect(row.label, job.label);
      expect(job.stage, TaskStage.approval);
      expect(row.stage, job.stage);
      PersonalTask daemon(String profile) => PersonalTask.daemon(
        profile: profile,
        id: 'reservation',
        phase: 'unknown',
      );
      expect(daemon('profile-1').label, isNot(row.label));
      expect(daemon('profile-1').label, isNot(daemon('profile-2').label));
      expect(daemon('profile-1').stage, TaskStage.uncertain);
      expect(TaskStage.dispatch('unrecognised'), TaskStage.uncertain);
      expect(TaskStage.dispatch('unrecognised').needsAttention, isTrue);
    },
  );
  testWidgets(
    'read-only recovery index refreshes changed rows and hides revoked projects',
    (t) async {
      final api = Journal();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      var visits = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: RecoveryIndex(
                handle: 'h',
                project: const StudioProject(
                  id: 'p',
                  revision: 'r',
                  title: 'current',
                  pinned: false,
                  locked: false,
                  sessions: 1,
                  workspaceId: 'w',
                ),
                current: () => true,
                batch: () => visits++,
              ),
            ),
          ),
        ),
      );
      expect(api.reads, 0);
      await t.tap(find.byKey(const ValueKey('resume-index')));
      await t.pumpAndSettle();
      expect(find.textContaining('结果未确认'), findsOneWidget);
      expect(find.textContaining('保留草稿'), findsOneWidget);
      await t.tap(find.byKey(const ValueKey('task-attention')));
      await t.pumpAndSettle();
      expect(find.textContaining('保留草稿'), findsNothing);
      expect(find.text('工作区 · run'), findsOneWidget);
      expect(api.reads, 1);
      api.changed = true;
      await t.tap(find.text('项目修复 · 1/2 步'));
      await t.pumpAndSettle();
      expect(visits, 0);
      expect(find.textContaining('记录已经变化'), findsOneWidget);
      await t.tap(find.text('项目修复 · 2/2 步'));
      await t.pumpAndSettle();
      expect(visits, 1);
      api.locked = true;
      await t.pump(const Duration(seconds: 6));
      await t.pumpAndSettle();
      expect(find.textContaining('工作区 · run'), findsNothing);
      expect(find.textContaining('无法确认项目版本'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
