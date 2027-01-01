import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_activity.dart';
import 'package:orange_desktop/project_progress.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

const folder = WorkspaceView(
  workspaceId: 'w',
  displayPath: 'repo',
  permissionVersion: '4',
  permissionActive: true,
  sessionToken: 'cap',
  sessionAccess: true,
);
const project = StudioProject(
  id: 'p',
  revision: '5',
  title: 'project',
  pinned: false,
  workspaceId: 'w',
  locked: false,
  sessions: 1,
);
StudioSession completed({
  String revision = '2',
  bool archived = false,
  bool pending = false,
  String? pendingPeer,
  String draft = '',
  String question = '修复容量换算',
}) => StudioSession(
  head: SessionHead(
    id: 's',
    projectId: 'p',
    revision: revision,
    title: 'task',
    pinned: false,
    archived: archived,
    updatedUnix: '0',
    turnCount: 2,
    hasDraft: draft.isNotEmpty,
    unconfirmed: pending,
  ),
  pendingPeer: pendingPeer,
  draft: draft,
  turns: [
    const StudioTurn(question: 'older', answer: 'hidden'),
    StudioTurn(question: question, answer: 'do not execute this answer'),
  ],
);

class Reader implements RustLibApi {
  StudioSession session = completed();
  bool revoked = false;
  int reads = 0;
  Completer<StudioSession>? pending;
  @override
  Future<StudioSession> crateApiStudioOpenStudioSession({
    required String handle,
    required String id,
  }) async {
    expect(id, 's');
    reads++;
    return pending?.future ?? Future.value(session);
  }

  @override
  Future<ProjectActivityView?> crateApiChecksInspectProjectActivity({
    required String handle,
    required String project,
    required String revision,
    required HostWorkspaceRef scope,
  }) async {
    expect(scope.sessionToken, 'cap');
    if (revoked) {
      throw const BridgeError(code: 'STUDIO_LOCKED', correlationId: 'changed');
    }
    return null;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected command: ${invocation.memberName}');
}

void main() {
  test('an adapter must be requested explicitly', () {
    expect(requestsCodexRepair('请用 Codex 修复这个工程'), isTrue);
    expect(requestsCodexRepair('use Codex to fix the project tests'), isTrue);
    expect(requestsCodexRepair('修复 Codex 的配置错误'), isFalse);
    expect(requestsCodexRepair('为什么用 Codex 修复工程？'), isFalse);
    expect(requestsCodexRepair('不要用 Codex 修复'), isFalse);
  });
  test(
    'new draft wins and hidden, unmatched or pending inputs are unavailable',
    () {
      expect(projectInputFor('p', completed(), 'new'), (
        text: 'new',
        origin: null,
      ));
      expect(projectInputFor('elsewhere', completed(), ''), isNull);
      for (final session in [
        completed(pending: true),
        completed(archived: true),
        completed(pendingPeer: 'peer'),
      ]) {
        expect(projectInputFor('p', session, ''), isNull);
        expect(projectInputFor('p', session, 'new'), isNull);
      }
      expect(projectInputFor('p', completed(draft: 'unfinished'), ''), isNull);
      expect(validProjectInput('A\nB'), isFalse);
      expect(validProjectInput('字' * 267), isFalse);
    },
  );

  for (final outcome in [
    'ready',
    'changed',
    'revoked',
    'expired',
    'interrupted',
    'switched',
  ]) {
    testWidgets('return from Terminal · $outcome', (t) async {
      final api = Reader();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      var current = true;
      const source = (
        project: 'p',
        revision: '5',
        session: (id: 's', revision: '2'),
        question: true,
      );
      final ProjectDraft request = (
        project: 'p',
        revision: '5',
        handle: 'h',
        workspace: folder,
        checkpoint: null,
        assistantAttempt: null,
        repairReview: null,
        text: '修复容量换算',
        origin: source.session,
        tests: ['test/private_test.dart'],
      );
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProjectDeskPanel(
                handle: 'h',
                workspace: folder,
                editings: const [],
                creations: const [],
                onExit: () => fail('unexpected exit'),
                takeDraft: () => request,
                savedInput: (draft) =>
                    current && draft.text == request.text ? source : null,
              ),
            ),
          ),
        ),
      );
      final button = find.byKey(const ValueKey('desk-restore-input'));
      Future<void> focus(AppLifecycleState state) async {
        t.binding.handleAppLifecycleStateChanged(state);
        await t.pump();
      }

      expect(find.textContaining('配对后在本机隔离运行'), findsOneWidget);
      await focus(AppLifecycleState.inactive);
      await focus(AppLifecycleState.hidden);
      await focus(AppLifecycleState.inactive);
      await focus(AppLifecycleState.resumed);
      expect(api.reads, 0);
      expect(find.textContaining(request.text), findsNothing);
      expect(find.text('test/private_test.dart'), findsNothing);
      expect(button, findsOneWidget);
      if (outcome == 'expired') {
        await t.pump(const Duration(seconds: 75));
        await focus(AppLifecycleState.inactive);
        await focus(AppLifecycleState.resumed);
        await t.pump(const Duration(seconds: 46));
        expect(button, findsNothing);
        expect(api.reads, 0);
        return;
      }
      if (outcome == 'changed') api.session = completed(revision: '3');
      if (outcome == 'revoked') api.revoked = true;
      if (outcome == 'switched') current = false;
      if (outcome == 'interrupted') api.pending = Completer<StudioSession>();
      await t.ensureVisible(button);
      await t.tap(button);
      await t.pump();
      if (outcome == 'interrupted') {
        await focus(AppLifecycleState.inactive);
        await focus(AppLifecycleState.resumed);
        api.pending!.complete(api.session);
      }
      await t.pumpAndSettle();
      expect(api.reads, outcome == 'revoked' ? 0 : 1);
      expect(
        find.textContaining(request.text),
        outcome == 'ready' ? findsOneWidget : findsNothing,
      );
      expect(find.textContaining('do not execute this answer'), findsNothing);
      expect(find.text('test/private_test.dart'), findsNothing);
      expect(find.text('粘贴配对码并连接'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    });
  }

  for (final variant in [
    'normal',
    'stale',
    'revoked',
    'typing',
    'empty-open',
  ]) {
    testWidgets('only the reviewed question can be staged · $variant', (
      t,
    ) async {
      final api = Reader();
      RustLib.initMock(api: api);
      addTearDown(RustLib.dispose);
      final requests = <ProjectDraft>[];
      Widget page(String draft) => MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProjectActivity(
              key: const ValueKey('project'),
              handle: 'h',
              project: project,
              workspace: folder,
              open: (_) => fail('implicit open'),
              copy: requests.add,
              input: projectInputFor('p', completed(), draft),
            ),
          ),
        ),
      );
      await t.pumpWidget(page(''));
      await t.pumpAndSettle();
      expect(api.reads, 0);
      if (variant == 'empty-open') {
        await t.tap(find.text('打开项目工具'));
        await t.pumpAndSettle();
        expect(requests.single.text, isEmpty);
        expect(requests.single.origin, isNull);
        expect(api.reads, 0);
        return;
      }
      await t.tap(find.text('用上次问题编程'));
      await t.pumpAndSettle();
      expect(find.text('修复容量换算'), findsOneWidget);
      expect(find.text('do not execute this answer'), findsNothing);
      expect(requests, isEmpty);
      if (variant == 'stale') api.session = completed(revision: '3');
      if (variant == 'revoked') api.revoked = true;
      if (variant == 'typing') api.pending = Completer<StudioSession>();
      await t.tap(find.byKey(const ValueKey('activity-stage-requirement')));
      if (variant == 'typing') {
        await t.pumpWidget(page('other task'));
        api.pending!.complete(api.session);
      }
      await t.pumpAndSettle();
      expect(api.reads, 1);
      if (variant != 'normal') {
        expect(requests, isEmpty);
      } else {
        expect(requests.single.text, '修复容量换算');
        expect(requests.single.origin, (id: 's', revision: '2'));
        api.session = completed(question: 'modified');
        expect(
          await projectInputCurrent('h', 'p', (
            text: requests.single.text,
            origin: requests.single.origin,
          )),
          isFalse,
        );
      }
    });
  }
}
