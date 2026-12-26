import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/project_batch.dart';
import 'package:orange_desktop/codex_repair_loop.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

const scope = HostWorkspaceRef(
  workspaceId: 'fixture',
  permissionVersion: '1',
  sessionToken: 'new-session',
);
const task = ProjectRepairRequest(
  scope: scope,
  session: 'session',
  reviewed: 'reviewed',
  project: 'project',
  objective: '',
);
const paths = ['lib/a.dart', 'lib/b.dart'];
CodexRepairChoice choice(int i) => CodexRepairChoice(
  path: paths[i],
  sha256: 'sha$i',
  before: 'int f$i() => 1;',
  goal: 'Return two',
);
CodexRepairStep step(int i, String phase, {int attempts = 1}) =>
    CodexRepairStep(
      choice: choice(i),
      phase: phase,
      attempts: phase == 'ready' ? 0 : attempts,
      candidate: phase == 'proposed' ? 'int f$i() => 2;' : null,
    );

class Api implements RustLibApi {
  final log = <String>[];
  final steps = [step(0, 'ready'), step(1, 'ready')];
  Completer<void>? hold;
  bool invalidFirst = false;
  bool tamper = false;
  bool saved = true;
  int revision = 0;
  int tickets = 0;
  int modelLookups = 0;
  String? peer;
  @override
  Future<List<OwnedDevice>> crateApiOwnedNodeListOwnedDevices({
    required String handle,
  }) async => const [
    OwnedDevice(
      modelSha256: LocalWeights.nine,
      device: 'test-device',
      peer: 'test-peer',
      endpoint: 'https://127.0.0.1:8443',
      backend: 'nvidia-llama.cpp',
      state: 'ready',
    ),
  ];
  @override
  Future<OwnedReview> crateApiChecksReviewCodexBatchStep({
    required String handle,
    required CodexRepairCommand command,
  }) async {
    log.add('review');
    expect(command.modelId, isNull);
    expect(command.requestId, isNull);
    expect(command.revision, 'r0');
    return OwnedReview(
      reviewId: 'offer',
      device: 'test-device',
      peer: 'test-peer',
      digest: 'digest',
      endpoint: 'https://127.0.0.1:8443',
      modelSha256: LocalWeights.nine,
      backend: 'nvidia-llama.cpp',
      question: choice(0).before,
      outputLimit: 128,
      expiresUnix: '4000000000',
    );
  }

  @override
  Future<void> crateApiOwnedNodeDiscardOwnedReview({
    required String handle,
    required String reviewId,
  }) async {
    expect(reviewId, 'offer');
    log.add('discard-preview');
  }

  @override
  Future<ProjectGitView> crateApiChecksInspectProjectHead({
    required String handle,
    required HostWorkspaceRef scope,
    required String session,
  }) async => const ProjectGitView(head: 'new', files: [], patch: '');
  @override
  Future<void> crateApiChatCancelLocalChat({
    required String handle,
    required String requestId,
  }) async {
    expect(requestId, 'ticket-1');
    log.add('cancel');
  }

  @override
  Future<ModelConnectionView> crateApiHostCurrentModelConnection({
    required String handle,
  }) async {
    modelLookups++;
    return const ModelConnectionView(
      modelId: 'local',
      displayName: 'model',
      contextTokens: 4096,
      verification: 'fixture',
    );
  }

  @override
  Future<ProjectReportView> crateApiChecksRunProjectDesk({
    required String handle,
    required ProjectDeskRequest request,
  }) async {
    log.add(request.operation);
    expect(request.scope, task.scope);
    expect(request.session, task.session);
    expect(request.reviewed, task.reviewed);
    expect(request.editingToken, isNull);
    expect(request.creationToken, isNull);
    expect((jsonDecode(request.declarations) as List).length, 2);
    return const ProjectReportView(
      language: 'dart',
      phase: 'unresolved',
      paths: paths,
      fingerprint: 'after',
      passed: 1,
      failed: 3,
      attempts: 1,
      diagnostics: 'failed',
      diff: '',
    );
  }

  @override
  Future<String> crateApiChatPrepareLocalChat({required String handle}) async =>
      'ticket-${++tickets}';
  @override
  Future<StudioReferencePlan> crateApiStudioStudioReferences({
    required String handle,
    required String projectId,
    required HostWorkspaceRef scope,
    required List<String> paths,
  }) async {
    final item = choice(paths.single == 'lib/a.dart' ? 0 : 1);
    return StudioReferencePlan(
      files: [
        StudioAttachment(
          path: item.path,
          sha256: item.sha256,
          text: item.before,
          totalBytes: '14',
          truncated: false,
        ),
      ],
      fingerprint: item.sha256,
      usedBytes: 60,
      limitBytes: 3000,
    );
  }

  @override
  Future<CodexRepairPlan?> crateApiChecksCodexRepairBatch({
    required String handle,
    required CodexRepairCommand command,
  }) async {
    expect(command.context, task);
    log.add(command.action);
    if (command.action == 'load' && !saved) return null;
    if (command.action == 'create') {
      expect(command.choices.length, 2);
      peer = command.devicePeer;
      if (peer != null) expect(command.modelId, isNull);
      saved = true;
    } else if (command.action != 'load') {
      expect(command.revision, 'r$revision');
    }
    if ({'step', 'retry'}.contains(command.action)) {
      expect(command.requestId, 'ticket-$tickets');
      if (hold != null) await hold!.future;
      final i = tamper ? 1 : command.index;
      steps[i] = step(
        i,
        invalidFirst && i == 0 && command.action == 'step'
            ? 'invalid'
            : 'proposed',
        attempts: steps[i].attempts + 1,
      );
      revision++;
    }
    return CodexRepairPlan(
      devicePeer: peer,
      revision: 'r$revision',
      steps: List.of(steps),
      budget: 4,
      used: steps.fold<int>(0, (n, s) => n + s.attempts),
      stale: false,
      draft: command.action == 'draft'
          ? jsonEncode([
              for (final s in steps)
                {
                  'key': s.choice.path,
                  'before': s.choice.before,
                  'after': tamper ? 'changed' : s.candidate,
                },
            ])
          : null,
    );
  }

  @override
  dynamic noSuchMethod(Invocation i) =>
      throw StateError('Unexpected operation ${i.memberName}');
}

void main() {
  late Api api;
  late List<RepairDraft> drafts;
  setUp(() {
    api = Api();
    drafts = [];
    RustLib.initMock(api: api);
  });
  tearDown(RustLib.dispose);
  Future<void> open(
    WidgetTester t, {
    ValueChanged<CodexRepairPlan>? onAgent,
    CheckedDeviceBatch? resume,
  }) async {
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProjectBatch(
              key: ValueKey(resume),
              gateway: const ChatGateway('handle'),
              task: task,
              paths: paths,
              rejected: resume != null,
              onAgent: onAgent,
              checkedDeviceBatch: resume,
              onDraft: drafts.add,
            ),
          ),
        ),
      ),
    );
    if (resume == null) await t.tap(find.byKey(const ValueKey('batch-open')));
    await t.pumpAndSettle();
    expect(api.tickets, 0);
  }

  Future<void> tap(WidgetTester t, String label) async {
    final button = find.text(label);
    await t.ensureVisible(button);
    await t.pump();
    await t.tap(button);
    await t.pump();
  }

  CodexRepairLoop driver({ProjectGitView? git}) => CodexRepairLoop(
    gateway: const ChatGateway('handle'),
    task: task,
    git: git,
    status: (_) {},
    plan: CodexRepairPlan(
      devicePeer: api.peer,
      revision: 'r0',
      used: api.steps.fold<int>(0, (v, s) => v + s.attempts),
      budget: 4,
      steps: List.of(api.steps),
      stale: false,
    ),
  );

  testWidgets(
    'device candidates run one isolated check and reopen for review without another submission',
    (t) async {
      api.peer = 'test-peer';
      api.steps[0] = step(0, 'proposed');
      api.steps[1] = step(1, 'proposed');
      CodexRepairPlan? selected;
      await open(t, onAgent: (plan) => selected = plan);
      expect(find.byKey(const ValueKey('agent-auto')), findsNothing);
      await tap(t, '在本机隔离复测');
      final loop = CodexRepairLoop(
        gateway: const ChatGateway('handle'),
        task: task,
        plan: selected!,
        status: (_) {},
      );
      final report = await loop.run();
      expect(report.phase, 'unresolved');
      expect(loop.runs, 1);
      await expectLater(loop.run(), throwsStateError);
      await open(
        t,
        onAgent: (_) => fail('stale repeat'),
        resume: (peer: api.peer!, revision: 'r0', report: task.reviewed),
      );
      expect(find.text('在本机隔离复测'), findsNothing);
      expect(find.text('按失败断言定位并预览修订'), findsOneWidget);
      expect(api.log, ['load', 'draft', 'patch_set', 'load']);
      expect((api.tickets, api.modelLookups), (0, 0));
    },
  );

  test(
    'pending or changed device suggestions cannot reach the compiler',
    () async {
      api.peer = 'test-peer';
      api.steps[0] = step(0, 'proposed');
      api.steps[1] = step(1, 'unconfirmed');
      await expectLater(driver().run(), throwsStateError);
      api.steps[1] = step(1, 'proposed');
      api.tamper = true;
      await expectLater(driver().run(), throwsStateError);
      expect(api.log, ['draft']);
      expect((api.tickets, api.modelLookups), (0, 0));
    },
  );

  test(
    'a changed neighboring step is rejected before any second call',
    () async {
      api.tamper = true;
      await expectLater(driver().run(), throwsStateError);
      expect(api.log, ['step']);
      expect(api.tickets, 1);
    },
  );

  test('Codex cannot continue after Git HEAD changes', () async {
    await expectLater(
      driver(
        git: const ProjectGitView(head: 'old', files: [], patch: ''),
      ).run(),
      throwsStateError,
    );
    expect(api.tickets, 0);
    expect(api.log, isEmpty);
  });

  test(
    'Codex never redispatches a pending claim or retries a prior failure',
    () async {
      for (final phase in ['unconfirmed', 'invalid']) {
        api.steps[0] = step(0, phase);
        await expectLater(driver().run(), throwsStateError);
      }
      expect(api.tickets, 0);
      expect(api.log, isEmpty);
    },
  );

  test('Codex stops before tools can consume a late candidate', () async {
    api.hold = Completer<void>();
    final agent = driver();
    final result = expectLater(agent.run(), throwsStateError);
    await Future<void>.delayed(Duration.zero);
    expect(api.log, ['step']);
    agent.stop();
    api.hold!.complete();
    await result;
    expect(api.log, ['step', 'cancel']);
    expect(api.tickets, 1);
  });

  testWidgets(
    'a paired batch cannot auto-run and a dismissed review sends nothing',
    (t) async {
      api.saved = false;
      await open(t);
      await tap(t, '选择设备');
      await tap(t, 'Qwen3.5 9B');
      for (var i = 0; i < 2; i++) {
        await tap(t, '${i + 1}. ${paths[i]}');
        await t.pumpAndSettle();
        await t.enterText(find.byKey(ValueKey('batch-goal-$i')), 'Return two');
        await t.pump();
      }
      await tap(t, '保存计划，不运行');
      expect(api.peer, 'test-peer');
      expect(find.text('批准生成剩余步骤'), findsNothing);
      await tap(t, '预览第 1 步发送内容');
      expect(find.byKey(const ValueKey('batch-device-send')), findsOneWidget);
      await tap(t, '放弃发送');
      expect(api.log, ['load', 'create', 'review', 'discard-preview']);
      expect(api.tickets, 0);
      expect(drafts, isEmpty);
    },
  );

  testWidgets('a new selection is split by file, saving never starts a turn', (
    t,
  ) async {
    api.saved = false;
    await open(t);
    for (var i = 0; i < 2; i++) {
      await tap(t, '${i + 1}. ${paths[i]}');
      await t.pumpAndSettle();
      await t.enterText(find.byKey(ValueKey('batch-goal-$i')), 'Return two');
      await t.pump();
    }
    await tap(t, '保存计划，不运行');
    await t.pumpAndSettle();
    expect(api.log, ['load', 'create']);
    expect(api.tickets, 0);
    expect(drafts, isEmpty);
  });
  testWidgets(
    'pause after first step, reload, continue, review then merge only',
    (t) async {
      api.hold = Completer<void>();
      await open(t);
      await tap(t, '批准生成剩余步骤');
      await tap(t, '本步结束后暂停');
      api.hold!.complete();
      await t.pumpAndSettle();
      expect(api.log, ['load', 'step']);
      await t.pumpWidget(const SizedBox.shrink());
      api.tickets = 0;
      await open(t);
      expect(api.log, ['load', 'step', 'load']);
      expect(find.textContaining('已准备 1/2'), findsOneWidget);
      await tap(t, '批准生成剩余步骤');
      await t.pumpAndSettle();
      expect(api.tickets, 1);
      expect(drafts, isEmpty);
      await tap(t, '合并为可编辑补丁草稿');
      await t.pumpAndSettle();
      expect(api.log, ['load', 'step', 'load', 'step', 'draft']);
      expect(drafts.single.keys, paths);
      expect(drafts.single[paths.last]!.after, 'int f1() => 2;');
    },
  );
  testWidgets('only definite format failure gets a bounded retry', (t) async {
    api.invalidFirst = true;
    await open(t);
    await tap(t, '批准生成剩余步骤');
    await t.pumpAndSettle();
    expect(api.log, ['load', 'step', 'retry', 'step']);
    expect(find.textContaining('调用 3/4'), findsOneWidget);
    expect(drafts, isEmpty);
  });
  testWidgets('uncertain prior dispatch does not resume or retry implicitly', (
    t,
  ) async {
    api.steps[0] = step(0, 'unconfirmed');
    await open(t);
    await t.pump(const Duration(seconds: 12));
    expect(api.log, ['load']);
    expect(find.text('批准生成剩余步骤'), findsNothing);
    await tap(t, '批准重试此步');
    await t.pumpAndSettle();
    expect(api.log, ['load', 'retry']);
    expect(find.textContaining('已准备 1/2'), findsOneWidget);
  });
}
