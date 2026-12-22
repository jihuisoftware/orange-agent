import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/repository_reader.dart';
import 'package:orange_desktop/src/rust/api/repository.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

class _Repository implements RustLibApi {
  final previews = <RepositoryReadReview>[];
  final discarded = <String>[];
  final discardedHosts = <String>[];
  final reads = <String>[];
  final unexpected = <Symbol>[];
  Completer<void>? fetching;
  Completer<void>? preparing;
  Completer<String>? localTask;
  final localPreparations = <String>[];
  final cancellations = <(String, String)>[];
  String? error;
  bool wrong = false;
  bool wrongProvider = false, wrongReview = false;
  @override
  Future<ModelConnectionView> crateApiHostCurrentModelConnection({
    required String handle,
  }) async {
    expect(handle, 'owner');
    return const ModelConnectionView(
      modelId: 'local',
      displayName: 'local',
      contextTokens: 2048,
      verification: 'verified',
    );
  }

  @override
  Future<String> crateApiChatPrepareLocalChat({required String handle}) {
    localPreparations.add(handle);
    return localTask!.future;
  }

  @override
  Future<void> crateApiChatCancelLocalChat({
    required String handle,
    required String requestId,
  }) async {
    cancellations.add((handle, requestId));
  }

  @override
  Future<RepositoryReadReview> crateApiRepositoryReviewRepositoryReadV2({
    required String handle,
    required RepositoryReadRequest request,
  }) async {
    final p = RepositoryReadReview(
      provider: wrongReview ? 'github' : request.provider,
      id: 'id-${previews.length}',
      digest: 'bound',
      repositories: request.repositories,
      action: request.action,
      target: request.target,
      revision: request.revision,
      page: request.page,
      authenticated: request.authenticated,
      maxRequests: 2,
    );
    previews.add(p);
    await preparing?.future;
    return p;
  }

  @override
  Future<RepositoryReadResult> crateApiRepositoryConfirmRepositoryRead({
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
    return RepositoryReadResult(
      provider: wrongProvider ? 'github' : p.provider,
      id: id,
      requests: 1,
      hasNext: p.action == 'list_issues' || p.action == 'list_merge_requests',
      excerpt: 'untrusted text',
      records: [
        RepositoryRecord(
          repository: wrong ? 'wrong/repo' : p.repositories.first,
          title: 'external item',
          number: ['list_issues', 'list_merge_requests'].contains(p.action)
              ? 5
              : 0,
          state: 'public',
          text: 'untrusted text',
          truncated: false,
        ),
      ],
    );
  }

  @override
  Future<void> crateApiRepositoryDiscardRepositoryRead({
    required String handle,
    required String id,
  }) async {
    discarded.add(id);
    discardedHosts.add(handle);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    unexpected.add(invocation.memberName);
    throw StateError('No automatic calls');
  }
}

void main() {
  Finder key(String name) => find.byKey(ValueKey('repository-$name'));
  Future<void> tap(WidgetTester t, Finder control) async {
    await t.ensureVisible(control);
    await t.pump();
    await t.tap(control);
    await t.pump();
    await t.pump(const Duration(milliseconds: 100));
  }

  Future<_Repository> boot(
    WidgetTester t, {
    RepositorySite site = RepositorySite.github,
    Future<bool> Function()? verifyProject,
  }) async {
    final api = _Repository();
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    addTearDown(() => expect(api.unexpected, isEmpty));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RepositoryReader(
            gateway: const ChatGateway('owner'),
            site: site,
            verifyProject: verifyProject,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    await t.enterText(key('repos'), 'one/repo');
    return api;
  }

  for (final site in RepositorySite.values) {
    testWidgets('project access lost before confirmation blocks ${site.name}', (
      t,
    ) async {
      bool access = true;
      final api = await boot(t, site: site, verifyProject: () async => access);
      await tap(t, key('review'));
      access = false;
      await tap(t, key('confirm'));
      await t.pumpAndSettle();
      expect(api.reads, isEmpty);
      expect(api.discarded, ['id-0']);
      expect(find.text('项目授权已变化'), findsOneWidget);
    });
    testWidgets('project revoked during ${site.name} fetch hides late reply', (
      t,
    ) async {
      bool access = true;
      final api = await boot(t, site: site, verifyProject: () async => access);
      api.fetching = Completer<void>();
      await tap(t, key('review'));
      await tap(t, key('confirm'));
      expect(api.reads, ['id-0']);
      access = false;
      await t.pump(const Duration(seconds: 3));
      api.fetching!.complete();
      await t.pumpAndSettle();
      expect(api.discarded, ['id-0']);
      expect(find.text('项目授权已变化'), findsOneWidget);
      expect(find.textContaining('untrusted text'), findsNothing);
      expect(api.localPreparations, isEmpty);
    });
  }

  testWidgets('GitLab namespace, merge request and IID each require consent', (
    t,
  ) async {
    final api = await boot(t, site: RepositorySite.gitlab);
    await t.enterText(key('repos'), 'one/sub/project');
    await tap(t, key('review'));
    expect(api.reads, isEmpty);
    expect(find.textContaining('向 gitlab.com'), findsOneWidget);
    expect(find.textContaining('api.github.com'), findsNothing);
    expect(api.previews.single.provider, 'gitlab');
    expect(api.previews.single.action, 'list_projects');
    await tap(t, key('confirm'));
    await tap(t, find.text('浏览开放的合并请求'));
    await tap(t, key('review'));
    expect(api.previews.last.action, 'list_merge_requests');
    expect(api.previews.last.repositories, ['one/sub/project']);
    await tap(t, key('confirm'));
    await tap(t, find.text('下一页'));
    await tap(t, key('review'));
    expect(api.previews.last.page, 2);
    await tap(t, key('confirm'));
    await tap(t, find.text('核对详情范围'));
    await tap(t, key('review'));
    expect(api.previews.last.action, 'read_merge_request');
    expect(api.previews.last.target, '5');
    expect(api.previews.last.page, 1);
    expect(api.reads, hasLength(3));
    await tap(t, key('discard'));
  });
  for (final late in [false, true]) {
    testWidgets(
      'switching providers clears credentials and in-flight results: $late',
      (t) async {
        final api = await boot(t, site: RepositorySite.gitlab);
        await tap(t, find.byType(SwitchListTile));
        await tap(t, key('review'));
        await t.enterText(key('token'), 'credential-fixture');
        if (late) {
          api.fetching = Completer();
          await tap(t, key('confirm'));
        }
        await t.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: RepositoryReader(
                gateway: ChatGateway('owner'),
                site: RepositorySite.github,
              ),
            ),
          ),
        );
        api.fetching?.complete();
        await t.pumpAndSettle();
        expect(find.textContaining('credential-fixture'), findsNothing);
        expect(find.textContaining('untrusted text'), findsNothing);
        expect(key('token'), findsNothing);
        expect(t.widget<TextField>(key('repos')).controller!.text, isEmpty);
        expect(api.discarded, ['id-0']);
        await t.enterText(key('repos'), 'another/repo');
        await tap(t, key('review'));
        expect(api.previews.last.provider, 'github');
        expect(api.previews.last.authenticated, isFalse);
        expect(api.previews.last.action, 'list_repositories');
        await tap(t, key('discard'));
      },
    );
  }
  Future<void> replaceHost(WidgetTester t) async {
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: RepositoryReader(
            gateway: ChatGateway('replacement'),
            site: RepositorySite.gitlab,
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  testWidgets('late review is discarded on its original host', (t) async {
    final api = await boot(t, site: RepositorySite.gitlab);
    api.preparing = Completer<void>();
    await tap(t, key('review'));
    expect(api.previews, hasLength(1));
    await replaceHost(t);
    await t.enterText(key('repos'), 'other/project');
    final old = api.preparing!;
    api.preparing = null;
    await tap(t, key('review'));
    old.complete();
    await t.pumpAndSettle();
    expect(api.discardedHosts, ['owner']);
    expect(api.discarded, ['id-0']);
    await tap(t, key('confirm'));
    expect(api.reads, ['id-1']);
    await tap(t, key('discard'));
    expect(api.discardedHosts, ['owner', 'replacement']);
  });

  testWidgets('late summary preparation cancels only on its original host', (
    t,
  ) async {
    final api = await boot(t, site: RepositorySite.gitlab);
    api.localTask = Completer<String>();
    await tap(t, key('review'));
    await tap(t, key('confirm'));
    await tap(t, key('show-excerpt'));
    await tap(t, key('summarize'));
    expect(api.localPreparations, ['owner']);
    await replaceHost(t);
    api.localTask!.complete('old-request');
    await t.pumpAndSettle();
    expect(api.discardedHosts, ['owner']);
    expect(api.cancellations, [('owner', 'old-request')]);
    expect(find.textContaining('untrusted text'), findsNothing);
    expect(key('summary'), findsNothing);
  });

  testWidgets('same provider on a different host cannot inherit a result', (
    t,
  ) async {
    final api = await boot(t, site: RepositorySite.gitlab);
    await tap(t, key('review'));
    await tap(t, key('confirm'));
    expect(find.text('untrusted text'), findsOneWidget);
    await replaceHost(t);
    expect(api.discardedHosts, ['owner']);
    expect(find.textContaining('untrusted text'), findsNothing);
    expect(key('show-excerpt'), findsNothing);
  });
  for (final review in [true, false]) {
    testWidgets(
      'mismatched provider cannot approve or expose results: $review',
      (t) async {
        final api = await boot(t, site: RepositorySite.gitlab);
        api.wrongReview = review;
        api.wrongProvider = !review;
        await tap(t, key('review'));
        if (!review) await tap(t, key('confirm'));
        await t.pumpAndSettle();
        expect(api.discarded, ['id-0']);
        expect(api.reads, hasLength(review ? 0 : 1));
        expect(key('confirm'), findsNothing);
        expect(key('show-excerpt'), findsNothing);
        expect(find.text('untrusted text'), findsNothing);
        expect(key('note'), findsOneWidget);
      },
    );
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
    'REPOSITORY_RATE',
    'REPOSITORY_TIMEOUT',
    'REPOSITORY_DENIED',
    'REPOSITORY_REDIRECT',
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
