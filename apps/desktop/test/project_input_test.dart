import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/project_activity.dart';
import 'package:orange_desktop/project_progress.dart';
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
