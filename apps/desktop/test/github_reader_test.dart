import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/github_reader.dart';
import 'package:orange_desktop/src/rust/api/github.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Github implements RustLibApi {
  final previews = <GithubReadReview>[];
  final discarded = <String>[];
  final reads = <String>[];
  final unexpected = <Symbol>[];
  Completer<void>? fetching;
  Completer<void>? preparing;
  String? error;
  bool wrong = false;
  @override
  Future<GithubReadReview> crateApiGithubReviewGithubRead({
    required String handle,
    required List<String> repositories,
    required String action,
    required String target,
    required String revision,
    required int page,
    required bool authenticated,
  }) async {
    final p = GithubReadReview(
      id: 'id-${previews.length}',
      digest: 'bound',
      repositories: repositories,
      action: action,
      target: target,
      revision: revision,
      page: page,
      authenticated: authenticated,
      maxRequests: 2,
    );
    previews.add(p);
    await preparing?.future;
    return p;
  }

  @override
  Future<GithubReadResult> crateApiGithubConfirmGithubRead({
    required String handle,
    required String id,
    required String digest,
    String? credential,
  }) async {
    final p = previews.last;
    expect(id, p.id);
    expect(digest, p.digest);
    expect(credential, p.authenticated ? 'credential-fixture' : null);
    reads.add(id);
    await fetching?.future;
    if (error != null) {
      throw BridgeError(code: error!, correlationId: 'secret-id');
    }
    return GithubReadResult(
      id: id,
      requests: 1,
      hasNext: p.action == 'list_issues',
      excerpt: 'untrusted text',
      records: [
        GithubRecord(
          repository: wrong ? 'wrong/repo' : p.repositories.first,
          title: 'external item',
          number: p.action == 'list_issues' ? 5 : 0,
          state: 'public',
          text: 'untrusted text',
          truncated: false,
        ),
      ],
    );
  }

  @override
  Future<void> crateApiGithubDiscardGithubRead({
    required String handle,
    required String id,
  }) async {
    discarded.add(id);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    unexpected.add(invocation.memberName);
    throw StateError('No automatic calls');
  }
}

void main() {
  Finder key(String name) => find.byKey(ValueKey('github-$name'));
  Future<void> tap(WidgetTester t, Finder control) async {
    await t.ensureVisible(control);
    await t.pump();
    await t.tap(control);
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
  }

  Future<_Github> boot(WidgetTester t) async {
    final api = _Github();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    addTearDown(() => expect(api.unexpected, isEmpty));
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: GithubReader(gateway: ChatGateway('owner'))),
      ),
    );
    await t.pumpAndSettle();
    await t.enterText(key('repos'), 'one/repo');
    return api;
  }

  testWidgets('new action, page and object each need an independent review', (
    t,
  ) async {
    final api = await boot(t);
    await tap(t, key('review'));
    expect(api.reads, isEmpty);
    await tap(t, key('confirm'));
    expect(api.reads, ['id-0']);
    await tap(t, find.text('浏览开放的问题'));
    expect(api.discarded, ['id-0']);
    expect(api.reads, hasLength(1));
    await tap(t, key('review'));
    expect(api.previews.last.page, 1);
    await tap(t, key('confirm'));
    await tap(t, find.text('下一页'));
    expect(api.reads, hasLength(2));
    await tap(t, key('review'));
    expect(api.previews.last.page, 2);
    await tap(t, key('confirm'));
    await tap(t, find.text('核对详情范围'));
    await tap(t, key('review'));
    expect(api.previews.last.action, 'read_issue');
    expect(api.previews.last.target, '5');
    expect(api.previews.last.page, 1);
    expect(api.reads, hasLength(3));
    await tap(t, key('discard'));
    expect(api.discarded, hasLength(4));
    expect(t.widget<TextField>(key('repos')).controller!.text, isEmpty);
  });
  for (final mode in [
    'decline',
    'late-review',
    'late-result',
    'inactive',
    'timeout',
  ]) {
    testWidgets('revocation hides credentials and results: $mode', (t) async {
      final api = await boot(t);
      if (mode == 'late-review') api.preparing = Completer();
      if (mode == 'late-result' || mode == 'inactive') {
        api.fetching = Completer();
      }
      await tap(t, find.byType(SwitchListTile));
      await tap(t, key('review'));
      if (mode != 'late-review') {
        expect(t.widget<TextField>(key('token')).obscureText, isTrue);
        await t.enterText(key('token'), 'credential-fixture');
        if (mode != 'decline') await tap(t, key('confirm'));
      }
      if (mode == 'inactive') {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      } else if (mode == 'timeout') {
        expect(find.text('untrusted text'), findsOneWidget);
        await t.pump(const Duration(minutes: 2));
      } else {
        await tap(t, key('discard'));
      }
      api.preparing?.complete();
      api.fetching?.complete();
      await t.pumpAndSettle();
      expect(api.discarded, ['id-0']);
      expect(
        api.reads.length,
        ['late-review', 'decline'].contains(mode) ? 0 : 1,
      );
      expect(key('token'), findsNothing);
      expect(find.textContaining('credential-fixture'), findsNothing);
      expect(find.textContaining('untrusted text'), findsNothing);
      expect(key('show-excerpt'), findsNothing);
    });
  }
  for (final mode in [
    'wrong',
    'GITHUB_RATE',
    'GITHUB_TIMEOUT',
    'GITHUB_DENIED',
    'GITHUB_REDIRECT',
  ]) {
    testWidgets('fail closed without auto retry: $mode', (t) async {
      final api = await boot(t);
      api.wrong = mode == 'wrong';
      api.error = api.wrong ? null : mode;
      await tap(t, key('review'));
      await tap(t, key('confirm'));
      await t.pumpAndSettle();
      expect(find.textContaining('secret-id'), findsNothing);
      expect(find.textContaining('untrusted text'), findsNothing);
      expect(key('note'), findsOneWidget);
      expect(api.reads, ['id-0']);
      expect(api.discarded, ['id-0']);
    });
  }
  testWidgets('narrow dialog keeps local summary opt-in', (t) async {
    await t.binding.setSurfaceSize(const Size(460, 510));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final api = await boot(t);
    await tap(t, key('review'));
    await tap(t, key('confirm'));
    expect(key('summarize'), findsNothing);
    await tap(t, key('show-excerpt'));
    expect(key('summarize'), findsOneWidget);
    expect(t.takeException(), isNull);
    await tap(t, key('discard'));
    expect(api.reads, hasLength(1));
  });
}
