import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/chat_reference.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_sources.dart';

const project = StudioProject(
  id: 'a',
  revision: 'r',
  title: 'Project',
  pinned: false,
  locked: false,
  sessions: 1,
);
SessionHead head({
  String revision = 'r',
  bool pending = false,
  bool archived = false,
}) => SessionHead(
  id: 's',
  projectId: 'a',
  revision: revision,
  title: 'Example',
  pinned: false,
  archived: archived,
  updatedUnix: '0',
  turnCount: 1,
  hasDraft: true,
  unconfirmed: pending,
);

class Fixture implements RustLibApi {
  @override
  Future<List<StudioProject>> crateApiStudioStudioProjects({
    required String handle,
  }) async => [project];
  @override
  Future<List<SessionHead>> crateApiStudioStudioSessions({
    required String handle,
    required String projectId,
    required String query,
    required bool archived,
  }) async => [];
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network or model request');
}

void main() {
  test(
    'only matching confirmed versions are excerpted and drafts stay private',
    () {
      final h = head();
      final session = StudioSession(
        head: h,
        draft: 'private draft',
        turns: [StudioTurn(question: '💡' * 100, answer: '橙' * 300)],
      );
      final source = ProjectExcerpt.from('a', h, session)!;
      expect(source.body, isNot(contains('private draft')));
      expect(source.body, isNot(contains('�')));
      expect(utf8.encode(source.body).length, lessThan(600));
      expect(ProjectExcerpt.from('b', h, session), isNull);
      expect(ProjectExcerpt.from('a', head(revision: 'new'), session), isNull);
      for (final no in [head(pending: true), head(archived: true)]) {
        expect(
          ProjectExcerpt.from(
            'a',
            no,
            StudioSession(head: no, draft: '', turns: session.turns),
          ),
          isNull,
        );
      }
    },
  );
  testWidgets(
    'revoking a selected quote clears the sheet and there is no remote path',
    (t) async {
      RustLib.initMock(api: Fixture());
      addTearDown(RustLib.dispose);
      var valid = true;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioSources(
              gateway: const ChatGateway('private'),
              project: project,
              isCurrent: () => true,
              localIdentity: null,
              protocol: 'chat_completions',
              memory: () =>
                  ChatReference('note', 'private note', () async => valid),
              knowledge: () =>
                  ChatReference('page', 'private page', () async => valid),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      for (final name in ['引用已打开的个人记忆', '引用已打开的知识片段']) {
        await t.ensureVisible(find.text(name));
        await t.tap(find.text(name));
        await t.pumpAndSettle();
      }
      expect(find.text('private note'), findsOneWidget);
      expect(find.text('private page'), findsOneWidget);
      expect(
        t
            .widget<FilledButton>(find.byKey(const ValueKey('sources-ask')))
            .onPressed,
        isNull,
      );
      valid = false;
      await t.pump(const Duration(seconds: 3));
      await t.pumpAndSettle();
      expect(find.text('private note'), findsNothing);
      expect(find.text('private page'), findsNothing);
      expect(find.textContaining('授权已变化'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );
}
