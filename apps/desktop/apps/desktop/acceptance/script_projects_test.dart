// Only the disposable, byte-checked fixtures created by check-script-projects.py.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['OA_LANGUAGE_ROOT']!;
  final coupled = env['OA_LANGUAGE_COUPLED'] == '1';
  late HostView host;
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-languages-[a-z0-9_]+$')));
    expect(Directory(root).resolveSymbolicLinksSync(), root);
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['OA_LANGUAGE_BRIDGE']!),
    );
    host = await initializeHost(applicationDataDirectory: '$root/profile');
  });
  tearDownAll(() async {
    await closeHost(handle: host.handle);
    RustLib.dispose();
  });
  for (final lang in ['python', 'typescript', 'rust']) {
    test('real $lang tool, stale evidence, separate edit consent and rollback', () async {
      final handle = host.handle;
      final dir = '$root/$lang';
      expect(Directory(dir).resolveSymbolicLinksSync(), dir);
      final home = Directory('$root/home-$lang')..createSync();
      final grant = await authorizeWorkspace(
        handle: handle,
        requestId: 'read-$lang',
        selectedDirectory: dir,
      );
      final scope = HostWorkspaceRef(
        workspaceId: grant.workspaceId,
        permissionVersion: grant.permissionVersion,
        sessionToken: grant.sessionToken!,
      );
      final process = await Process.start(
        env['OA_LANGUAGE_RUNNER']!,
        ['desk', dir],
        workingDirectory: root,
        includeParentEnvironment: false,
        environment: {
          'HOME': home.path,
          'PATH': '/usr/bin:/bin',
          for (final name in ['ORANGE_PYTHON', 'ORANGE_NODE', 'ORANGE_CARGO'])
            name: env[name]!,
        },
      );
      final code = Completer<String>();
      process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('OA1-') && !code.isCompleted) {
              code.complete(line);
            }
          });
      process.stderr.drain<void>();
      await process.stdin.close();
      String? id;
      try {
        final session = await pairProjectDesk(
          handle: handle,
          scope: scope,
          code: await code.future.timeout(const Duration(seconds: 10)),
        );
        id = session.id;
        expect(session.language, lang);
        Future<ProjectReportView> run(
          String op, {
          String ref = '',
          String? edit,
        }) => runProjectDesk(
          handle: handle,
          request: ProjectDeskRequest(
            scope: scope,
            session: session.id,
            operation: op,
            reviewed: ref,
            editingToken: edit,
            goal: '',
            declarations: '',
          ),
        );
        Future<ProjectGitView> inspect() => inspectProjectHead(
          handle: handle,
          scope: scope,
          session: session.id,
        );
        final before = coupled ? await inspect() : null;
        if (coupled) expect(before!.patch, isEmpty);
        final original = await run('check');
        expect(
          [original.language, original.phase, original.failed],
          [lang, 'checked', 2],
        );
        final denied = throwsA(isA<BridgeError>());
        await expectLater(run('repair', ref: '0' * 64), denied);
        final candidate = await run('repair', ref: original.fingerprint);
        expect(
          [
            candidate.phase,
            candidate.recheckedPassed,
            candidate.recheckedFailed,
          ],
          ['proposed', coupled ? 3 : 2, 0],
        );
        expect(candidate.attempts, inInclusiveRange(1, 24));
        final adds =
            const LineSplitter()
                .convert(candidate.diff)
                .where((l) => l.startsWith('+') && !l.startsWith('+++'))
                .toList()
              ..sort();
        if (coupled) {
          expect(original.passed, 1);
          expect(adds, switch (lang) {
            'python' => [
              '+    return min(value, 250)',
              '+    return units * cents',
            ],
            'typescript' => [
              '+  return Math.min(value, 250);',
              '+  return units * cents;',
            ],
            _ => [
              '+pub fn product(a:i32,b:i32)->i32 { a * b }',
              '+pub fn sum(value:i32)->i32 { value.min(250) }',
            ],
          });
          expect((await inspect()).patch, isEmpty);
        } else {
          expect(adds, switch (lang) {
            'python' => ['+    return items * unit'],
            'typescript' => ['+  return stock - sold;'],
            _ => [
              '+pub fn product(a:i32,b:i32)->i32 { a * b }',
              '+pub fn sum(a:i32,b:i32)->i32 { a + b }',
            ],
          });
        }
        await expectLater(run('apply', ref: candidate.fingerprint), denied);
        final editing = await authorizeEditingAccess(
          handle: handle,
          workspaceId: grant.workspaceId,
          requestId: 'test-only-$lang',
          selectedDirectory: dir,
        );
        final written = await run(
          'apply',
          ref: candidate.fingerprint,
          edit: editing.sessionToken,
        );
        expect(written.phase, 'applied');
        if (coupled) {
          final change = await inspect();
          expect(change.head, before!.head);
          expect(change.patch, candidate.diff);
        }
        await expectLater(
          run('apply', ref: candidate.fingerprint, edit: editing.sessionToken),
          denied,
        );
        final restored = await run(
          'rollback',
          ref: written.fingerprint,
          edit: editing.sessionToken,
        );
        expect(restored.phase, 'reverted');
        expect(restored.recheckedFailed, 2);
        if (coupled) {
          final finalView = await inspect();
          expect(finalView.head, before!.head);
          expect(finalView.patch, isEmpty);
          expect(restored.recheckedPassed, 1);
        }
        stdout.writeln(
          'LANGUAGE_DESK $lang baseline=2 failed verified=${coupled ? 3 : 2} coupled=$coupled stale=denied unapproved=denied replay=denied rollback=true',
        );
      } finally {
        if (id != null) await closeProjectDesk(handle: handle, session: id);
        process.kill();
        await process.exitCode.timeout(const Duration(seconds: 5));
        await revokeWorkspace(
          handle: handle,
          workspaceId: grant.workspaceId,
          expectedVersion: grant.permissionVersion,
        );
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
