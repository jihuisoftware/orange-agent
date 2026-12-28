import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/chat_reference.dart';
import 'package:orange_desktop/history_digest.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_sources.dart';

import 'chat_gateway_test.dart' as chat show Fixture;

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
  int count = 1,
}) => SessionHead(
  id: 's',
  projectId: 'a',
  revision: revision,
  title: 'Example',
  pinned: false,
  archived: archived,
  updatedUnix: '0',
  turnCount: count,
  hasDraft: true,
  unconfirmed: pending,
);

class Fixture implements RustLibApi {
  StudioSession? session;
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
  }) async => [if (session != null) session!.head];
  @override
  Future<StudioSession> crateApiStudioOpenStudioSession({
    required String handle,
    required String id,
  }) async => session!;
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected network or model request');
}

void main() {
  final long = StudioSession(
    head: head(count: 12),
    draft: '秘密草稿',
    turns: [
      const StudioTurn(question: '必须保留原件。待办：核对净额', answer: '待办：核对税额'),
      const StudioTurn(question: '已完成：核对税额', answer: '已完成：核对净额'),
      for (int n = 3; n <= 12; n++)
        StudioTurn(question: '改第 $n 版', answer: '第 $n 版 ${"橙" * 400}'),
    ],
  );
  test(
    'twelve turns retain constraints and unresolved quotes within budget',
    () {
      final digest = HistoryDigest.from('a', long.head, long)!;
      expect(digest.pending, 1);
      expect(digest.body, contains('第1轮问  必须保留原件'));
      expect(digest.body, contains('待办：核对净额'));
      expect(digest.body, isNot(contains('待办：核对税额')));
      expect(digest.body, contains('第12轮答'));
      expect(digest.body, isNot(contains('秘密草稿')));
      expect(digest.body, isNot(contains('�')));
      expect(digest.ordinals.length, lessThanOrEqualTo(8));
      expect(
        utf8.encode(jsonEncode(digest.body)).length,
        lessThanOrEqualTo(1600),
      );
      expect(HistoryDigest.from('b', long.head, long), isNull);
      expect(
        HistoryDigest.from('a', head(count: 12, revision: 'new'), long),
        isNull,
      );
    },
  );
  testWidgets('digest and reviewed input vanish when the session is archived', (
    t,
  ) async {
    final api = Fixture()..session = long;
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StudioSources(
            gateway: const ChatGateway('private'),
            project: project,
            activeSession: 's',
            isCurrent: () => true,
            localIdentity: null,
            protocol: 'chat_completions',
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    final pick = find.byKey(const ValueKey('source-pick-0'));
    expect(t.widget<CheckboxListTile>(pick).value, isFalse);
    for (final button in [
      pick,
      find.byKey(const ValueKey('sources-preview')),
    ]) {
      await t.ensureVisible(button);
      await t.tap(button);
      await t.pumpAndSettle();
    }
    final wire = find.byKey(const ValueKey('sources-wire'));
    expect(t.widget<SelectableText>(wire).data, contains('待办：核对净额'));
    api.session = StudioSession(
      head: head(count: 12, archived: true),
      draft: '',
      turns: long.turns,
    );
    await t.pump(const Duration(seconds: 3));
    await t.pumpAndSettle();
    expect(wire, findsNothing);
    expect(pick, findsNothing);
    await t.pumpWidget(const SizedBox.shrink());
  });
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
      expect(source.coverage, contains('[0, 156) / 400'));
      expect(source.coverage, contains('[0, 420) / 900'));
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
      final preview = find.byKey(const ValueKey('sources-preview'));
      await t.ensureVisible(preview);
      await t.tap(preview);
      await t.pumpAndSettle();
      final wire = find.byKey(const ValueKey('sources-wire'));
      expect(t.widget<SelectableText>(wire).data, contains('private note'));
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
      expect(wire, findsNothing);
      expect(find.text('private page'), findsNothing);
      expect(find.textContaining('授权已变化'), findsOneWidget);
      await t.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a second preference replaces the first without changing other references',
    (t) async {
      RustLib.initMock(api: Fixture());
      addTearDown(RustLib.dispose);
      var number = 0;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioSources(
              gateway: const ChatGateway('private'),
              project: project,
              isCurrent: () => true,
              localIdentity: null,
              protocol: 'chat_completions',
              memory: () => ChatReference(
                'rule $number',
                'text $number',
                () async => true,
                binding: 'id-$number',
                memoryPurpose: number == 0 ? 'experience' : 'language',
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder f) async {
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pumpAndSettle();
      }

      await t.pumpAndSettle();
      for (number = 0; number < 3; number++) {
        await tap(find.text('引用已打开的个人记忆'));
      }
      Finder row(int n) => find.byKey(ValueKey('source-pick-$n'));
      List<bool?> values() => [
        for (var i = 0; i < 3; i++) t.widget<CheckboxListTile>(row(i)).value,
      ];
      expect(values(), [true, false, true]);
      await tap(row(1));
      expect(values(), [true, true, false]);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'revocation during inference drops the answer before the next timer tick',
    (t) async {
      RustLib.initMock(api: Fixture());
      addTearDown(RustLib.dispose);
      final gateway = chat.Fixture();
      var allowed = true;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StudioSources(
              gateway: gateway,
              project: project,
              isCurrent: () => true,
              localIdentity: 'local',
              protocol: 'chat_completions',
              memory: () => ChatReference(
                'goal',
                'selected rule',
                () async => allowed,
                binding: 'approved',
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      final attach = find.text('引用已打开的个人记忆');
      await t.ensureVisible(attach);
      await t.tap(attach);
      await t.pumpAndSettle();
      expect(gateway.localInput, isNull);
      await t.tap(find.byKey(const ValueKey('sources-ask')));
      await t.pump();
      expect(gateway.localInput?.wire, contains('selected rule'));
      allowed = false;
      gateway.answer.complete('private derived answer');
      await t.pump();
      await t.pump();
      expect(find.textContaining('无法确认回复来源'), findsOneWidget);
      expect(find.textContaining('private derived answer'), findsNothing);
      expect(find.text('selected rule'), findsNothing);
      expect(gateway.sent, 0);
      await t.pumpWidget(const SizedBox());
    },
  );
}
