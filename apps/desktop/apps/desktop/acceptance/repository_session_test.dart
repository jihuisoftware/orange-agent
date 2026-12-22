// Offline bridge acceptance. Authenticated reviews have no credential, so
// even a live permit must fail locally before creating an HTTP client.
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/repository.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

import '../integration_test/reopen_host.dart';

Matcher denied(String code) =>
    throwsA(isA<BridgeError>().having((e) => e.code, 'code', code));

Future<RepositoryReadReview> review(String handle, String provider) =>
    reviewRepositoryReadV2(
      handle: handle,
      request: RepositoryReadRequest(
        provider: provider,
        repositories: const ['local/sample'],
        action: provider == 'github' ? 'list_repositories' : 'list_projects',
        target: '',
        revision: '',
        page: 1,
        authenticated: true,
      ),
    );

Future<RepositoryReadResult> withoutToken(
  String handle,
  RepositoryReadReview p,
) => confirmRepositoryRead(
  handle: handle,
  id: p.id,
  digest: p.digest,
  credential: null,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('closed hosts cannot revoke or consume a new repository session', () async {
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_REPOSITORY_BRIDGE']!,
      ),
    );
    final temp = await Directory.systemTemp.createTemp(
      'oa-repository-session-',
    );
    String? active;
    try {
      final root = await temp.resolveSymbolicLinks();
      final handles = <String>{};
      for (var round = 0; round < 10; round++) {
        final provider = round.isEven ? 'github' : 'gitlab';
        final old = (await reopenHost('$root/first')).handle;
        active = old;
        expect(handles.add(old), isTrue);
        final previous = await review(old, provider);
        final oldTask = await ChatGateway(old).prepareLocal();
        await closeHost(handle: old);
        active = null;

        // Reopen the same data on alternating rounds, otherwise change profile.
        final path = round % 4 < 2 ? '$root/first' : '$root/second';
        final next = (await reopenHost(path)).handle;
        active = next;
        expect(handles.add(next), isTrue);
        final current = await review(next, provider);
        final gateway = ChatGateway(next);
        final task = await gateway.prepareLocal();
        expect(current.id, isNot(previous.id));
        expect(task, isNot(oldTask));
        await expectLater(
          discardRepositoryRead(handle: old, id: current.id),
          denied('STALE_HOST_HANDLE'),
        );
        await expectLater(
          ChatGateway(old).cancelLocal(task),
          denied('STALE_HOST_HANDLE'),
        );
        await expectLater(gateway.cancelLocal(oldTask), denied('CHAT_STALE'));
        await discardRepositoryRead(handle: next, id: previous.id);
        await expectLater(
          withoutToken(next, previous),
          denied('REPOSITORY_STALE'),
        );
        await gateway.cancelLocal(task);
        await expectLater(
          withoutToken(next, current),
          denied('REPOSITORY_TOKEN'),
        );
        await expectLater(
          withoutToken(next, current),
          denied('REPOSITORY_STALE'),
        );
        await closeHost(handle: next);
        active = null;
      }
      expect(handles, hasLength(20));
    } finally {
      if (active != null) await closeHost(handle: active);
      RustLib.dispose();
      await temp.delete(recursive: true);
    }
  });
}
