// Explicit, unauthenticated live acceptance. No account or local project data.
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/src/rust/api/repository.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/chat_gateway.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final provider = Platform.environment['ORANGE_REPOSITORY_PUBLIC_TEST'];
  final lab = provider == 'gitlab';
  test('one approved operation per public repository resource', () async {
    expect(provider, anyOf('github', 'gitlab'));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_REPOSITORY_BRIDGE']!,
      ),
    );
    final local = Platform.environment['ORANGE_REPOSITORY_PROFILE'];
    if (local != null) {
      expect(local, matches(RegExp(r'^/private/tmp/oa-gh-[a-z0-9_]+/client$')));
    }
    final fresh = local == null
        ? await Directory.systemTemp.createTemp('oa-github-')
        : Directory(local);
    String? active;
    try {
      final h = await initializeHost(
        applicationDataDirectory: await fresh.resolveSymbolicLinks(),
      );
      active = h.handle;
      // The fixture uses a separate real model host, not a bundled managed service.
      late final ModelConnectionView connection;
      if (local != null) {
        connection = await connectLocalModel(
          handle: h.handle,
          selectedDirectory: '$local/service',
        );
      }
      final repo = lab ? 'gitlab-org/cli' : 'octocat/Hello-World';
      final issues = lab ? repo : 'rust-lang/rust';
      Future<RepositoryReadResult> read(
        String action, {
        String? selectedProject,
        String target = '',
        String revision = '',
        int page = 1,
      }) async {
        final project = selectedProject ?? repo;
        final review = await reviewRepositoryReadV2(
          handle: h.handle,
          request: RepositoryReadRequest(
            provider: provider!,
            repositories: [project],
            action: action,
            target: target,
            revision: revision,
            page: page,
            authenticated: false,
          ),
        );
        expect(review.action, action);
        expect(review.provider, provider);
        expect(review.authenticated, isFalse);
        expect(review.repositories, [project]);
        Future<RepositoryReadResult> confirm() => confirmRepositoryRead(
          handle: h.handle,
          id: review.id,
          digest: review.digest,
        );
        try {
          final result = await confirm();
          expect(result.id, review.id);
          expect(result.provider, provider);
          expect(result.requests, inInclusiveRange(1, review.maxRequests));
          expect(
            result.records.every((row) => row.repository == project),
            isTrue,
          );
          await expectLater(
            confirm(),
            throwsA(
              isA<BridgeError>().having(
                (e) => e.code,
                'code',
                'REPOSITORY_STALE',
              ),
            ),
          );
          if (action == 'read_file' && local != null) {
            final gateway = ChatGateway(h.handle);
            final request = await gateway.prepareLocal();
            final summary = await summarizeRepositoryRead(
              handle: h.handle,
              id: result.id,
              excerpt: result.excerpt,
              requestId: request,
              modelId: connection.modelId,
            );
            expect(summary.trim().isNotEmpty, isTrue);
            expect(
              summary.toLowerCase(),
              lab
                  ? anyOf(contains('gitlab'), contains('glab'))
                  : contains('hello'),
            );
            await expectLater(
              summarizeRepositoryRead(
                handle: h.handle,
                id: result.id,
                excerpt: result.excerpt,
                requestId: request,
                modelId: connection.modelId,
              ),
              throwsA(
                isA<BridgeError>().having(
                  (e) => e.code,
                  'code',
                  'REPOSITORY_STALE',
                ),
              ),
            );
            debugPrint(
              'PUBLIC_SUMMARY local=true grounded=true replayDenied=true',
            );
          }
          await discardRepositoryRead(handle: h.handle, id: review.id);
          debugPrint(
            'PUBLIC_READ $action requests=${result.requests} replayDenied=true',
          );
          return result;
        } on BridgeError catch (e) {
          fail('$action ${e.code}');
        }
      }

      final selected = await read(lab ? 'list_projects' : 'list_repositories');
      expect(selected.records.single.state, 'public');
      final file = await read(
        'read_file',
        target: lab ? 'README.md' : 'README',
        revision: lab ? 'HEAD' : 'master',
      );
      expect(
        file.records.single.text.trim(),
        contains(lab ? 'GitLab' : 'Hello World'),
      );
      for (final kind in ['issue', lab ? 'merge_request' : 'pull_request']) {
        final action = 'list_${kind}s';
        var page = await read(action, selectedProject: issues);
        if (kind == 'issue' && page.hasNext) {
          final next = await read(action, selectedProject: issues, page: 2);
          if (page.records.isEmpty) page = next;
        }
        expect(page.records.isNotEmpty, isTrue);
        final n = page.records.first.number;
        final detail = await read(
          'read_$kind',
          selectedProject: issues,
          target: '$n',
        );
        expect(detail.records.single.number, n);
        expect(detail.records.single.title.isNotEmpty, isTrue);
      }
      debugPrint(
        'PUBLIC_${provider!.toUpperCase()} actions=6 accounts=0 writes=0',
      );
    } finally {
      if (active != null) await closeHost(handle: active);
      RustLib.dispose();
      if (local == null) await fresh.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
