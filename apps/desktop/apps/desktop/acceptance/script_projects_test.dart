// Only the disposable, byte-checked fixtures created by check-script-projects.py.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/studio.dart' as studio;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/project_location.dart';
import 'package:orange_desktop/project_report_panel.dart'
    show canPatchProjectSource, prepareCompilerDrafts;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['OA_LANGUAGE_ROOT']!;
  final coupled = env['OA_LANGUAGE_COUPLED'] == '1';
  final guided = env['OA_GUIDED_DIAGNOSIS'] == '1';
  final chain = env['OA_LANGUAGE_CHAIN'] == '1';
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
  for (final lang in ['python', 'typescript', 'rust', if (coupled) 'dart']) {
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
          for (final name in [
            'ORANGE_PYTHON',
            'ORANGE_NODE',
            'ORANGE_TYPESCRIPT_DIR',
            'ORANGE_CARGO',
            if (coupled) 'ORANGE_DART',
          ])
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
      final errors = process.stderr.transform(utf8.decoder).join();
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
          String patch = '',
        }) => runProjectDesk(
          handle: handle,
          request: ProjectDeskRequest(
            scope: scope,
            session: session.id,
            operation: op,
            reviewed: ref,
            editingToken: edit,
            goal: '',
            declarations: patch,
          ),
        );
        Future<ProjectGitView> inspect() => inspectProjectHead(
          handle: handle,
          scope: scope,
          session: session.id,
        );
        final before = coupled ? await inspect() : null;
        if (coupled) expect(before!.patch, isEmpty);
        late final studio.StudioToolScope origin;
        late final String project;
        if (guided || env['OA_LANGUAGE_COMPILER'] == '1') {
          project = await studio.createStudioProject(
            handle: handle,
            title: '隔离修订 $lang',
            workspace: scope,
          );
          final chat = await studio.createStudioSession(
            handle: handle,
            projectId: project,
          );
          final target = (await studio.studioProjects(handle: handle))
              .singleWhere((row) => row.id == project);
          origin = studio.StudioToolScope(
            projectId: project,
            projectRevision: target.revision,
            sessionId: chat.head.id,
            sessionRevision: chat.head.revision,
          );
          await studio.bindStudioRepairV2(
            handle: handle,
            scope: origin,
            workspace: scope,
            desk: session.id,
          );
        }
        Future<String> status(String expected, ProjectReportView report) async {
          final item = (await studio.studioDeliveries(
            handle: handle,
            scope: origin,
          )).single;
          expect(item.kind, 'repair');
          expect(item.state, expected);
          if (expected != 'applied') expect(item.digest, report.fingerprint);
          expect(item.digest, matches(RegExp(r'^[a-f0-9]{64}$')));
          return item.digest;
        }

        Future<ProjectDiagnosisView> step(
          String action, {
          String rev = '',
          String stamp = '',
          String patch = '',
        }) => projectDiagnosis(
          handle: handle,
          scope: scope,
          session: session.id,
          action: action,
          expected: rev,
          reviewed: stamp,
          patch: patch,
        );
        final checked = guided ? await step('check') : null;
        final original = checked?.report ?? await run('check');
        if (checked != null) {
          expect(checked.steps, 1);
          expect(
            checked.stage,
            env['OA_LANGUAGE_COMPILER'] == '1' ? 'compiler' : 'search',
          );
          expect((await step('inspect')).id, checked.id);
          await expectLater(step('check'), throwsA(isA<BridgeError>()));
          await expectLater(
            step('apply', rev: checked.revision, stamp: original.fingerprint),
            throwsA(isA<BridgeError>()),
          );
          expect((await step('inspect')).revision, checked.revision);
        }
        if (env['OA_LANGUAGE_COMPILER'] == '1') {
          await status('compile_failed', original);
          expect(
            [original.phase, original.passed, original.failed],
            ['checked', 0, 0],
          );
          expect(
            original.diagnostics,
            contains(switch (lang) {
              'typescript' => 'TS2322',
              'python' => 'SyntaxError',
              'rust' => 'cargo compilation',
              _ => 'dart analysis',
            }),
          );
          final expected = switch (lang) {
            'typescript' => [
              for (final name in ['pricing', 'limit'])
                {
                  'key': 'src/$name.ts',
                  'before': '): string {',
                  'after': '): number {',
                },
            ],
            'python' => [
              {
                'key': 'src/pricing.py',
                'before': '(units * cents',
                'after': '(units * cents)',
              },
              {
                'key': 'src/limit.py',
                'before': 'min(value, 250',
                'after': 'min(value, 250)',
              },
            ],
            'rust' => [
              for (final name in ['sum', 'product'])
                {'key': 'src/$name.rs', 'before': '->bool', 'after': '->i32'},
            ],
            _ => [
              for (final name in ['pricing', 'limit'])
                {'key': 'lib/$name.dart', 'before': 'String ', 'after': 'int '},
            ],
          };
          final blocked = throwsA(isA<BridgeError>());
          final issues = compilerHints(
            lang,
            original.diagnostics,
            original.paths.where((p) => canPatchProjectSource(lang, p)),
          );
          expect(
            issues.keys,
            unorderedEquals(expected.map((c) => c['key'])),
            reason: original.diagnostics,
          );
          for (final file in issues.entries) {
            final lines = File('$dir/${file.key}').readAsLinesSync();
            for (final hint in file.value) {
              expect(hint.line, inInclusiveRange(1, lines.length));
              expect(hint.column, greaterThan(0));
            }
          }
          stdout.writeln(
            'COMPILE_HINTS $lang files=${issues.length} lines=verified',
          );
          final suggested = await prepareCompilerDrafts(
            handle: handle,
            project: project,
            scope: scope,
            session: session.id,
            report: original,
            current: () => true,
          );
          expect(
            suggested.keys,
            unorderedEquals(expected.map((e) => e['key'])),
            reason: original.diagnostics,
          );
          final changes = <Map<String, String>>[];
          for (final sample in expected) {
            final path = sample['key']!;
            final patch = suggested[path]!;
            final text = File('$dir/$path').readAsStringSync();
            expect(
              text.replaceFirst(patch.before, patch.after),
              text.replaceFirst(sample['before']!, sample['after']!),
            );
            changes.add({
              'key': path,
              'before': patch.before,
              'after': patch.after,
            });
          }
          expect((await inspect()).patch, isEmpty);
          stdout.writeln(
            'COMPILE_DRAFTS $lang staged=${changes.length} writes=0',
          );
          await expectLater(run('repair', ref: original.fingerprint), blocked);
          final partial = checked == null
              ? await run(
                  'patch_sources',
                  ref: original.fingerprint,
                  patch: jsonEncode(changes.take(1).toList()),
                )
              : (await step(
                  'patch_sources',
                  rev: checked.revision,
                  stamp: original.fingerprint,
                  patch: jsonEncode(changes.take(1).toList()),
                )).report!;
          expect(partial.phase, 'unresolved');
          await status('unresolved', partial);
          expect(partial.diff, isEmpty);
          if (checked != null) {
            final stopped = await step('inspect');
            expect(stopped.stage, 'manual');
            expect(stopped.trials, 1);
            await expectLater(
              step(
                'patch_sources',
                rev: checked.revision,
                stamp: original.fingerprint,
                patch: jsonEncode(changes),
              ),
              blocked,
            );
            expect((await step('inspect')).revision, stopped.revision);
          }
          final plan = await run(
            'patch_sources',
            ref: partial.fingerprint,
            patch: jsonEncode(changes),
          );
          expect(plan.phase, 'proposed');
          await status('proposed', plan);
          expect((await run('review')).fingerprint, plan.fingerprint);
          expect([plan.recheckedPassed, plan.recheckedFailed], [3, 0]);
          expect((await inspect()).patch, isEmpty);
          await expectLater(run('apply', ref: plan.fingerprint), blocked);
          final editing = await authorizeEditingAccess(
            handle: handle,
            workspaceId: grant.workspaceId,
            requestId: 'compiler-$lang',
            selectedDirectory: dir,
          );
          final written = await run(
            'apply',
            ref: plan.fingerprint,
            edit: editing.sessionToken,
          );
          expect(written.phase, 'applied');
          final receipt = await status('applied', written);
          final reopened = await run('review');
          expect(reopened.diff, written.diff);
          expect(reopened.recheckedPassed, written.recheckedPassed);
          expect(await status('applied', reopened), receipt);
          if (written.fingerprint != reopened.fingerprint) {
            await expectLater(
              run(
                'rollback',
                ref: written.fingerprint,
                edit: editing.sessionToken,
              ),
              blocked,
            );
          }
          expect(written.recheckedPassed, 3);
          expect((await inspect()).patch, plan.diff);
          final reverted = await run(
            'rollback',
            ref: reopened.fingerprint,
            edit: editing.sessionToken,
          );
          expect(reverted.phase, 'reverted');
          await status('reverted', reverted);
          expect([reverted.recheckedPassed, reverted.recheckedFailed], [0, 0]);
          expect(reverted.diagnostics, original.diagnostics);
          expect((await inspect()).patch, isEmpty);
          stdout.writeln(
            'COMPILE_PATCH $lang files=2 original=blocked partial=denied first_suite=3 post_write=3 rollback=original_diagnostics',
          );
          return;
        }
        expect(
          [original.language, original.phase, original.failed],
          [lang, 'checked', 2],
        );
        final denied = throwsA(isA<BridgeError>());
        await expectLater(run('repair', ref: '0' * 64), denied);
        if (coupled) {
          final protected = original.paths.firstWhere(
            (path) => path.startsWith('tests/') || path.startsWith('test/'),
          );
          await expectLater(
            run(
              'patch_sources',
              ref: original.fingerprint,
              patch: jsonEncode([
                {'key': protected, 'before': '36', 'after': '0'},
              ]),
            ),
            denied,
          );
        }
        final response = checked == null
            ? null
            : await step(
                'repair',
                rev: checked.revision,
                stamp: original.fingerprint,
              );
        final candidate =
            response?.report ?? await run('repair', ref: original.fingerprint);
        if (response != null) {
          expect(response.id, checked!.id);
          expect(response.stage, 'review');
          expect(response.steps, 2);
          expect(response.trials, candidate.attempts);
          final saved = (await studio.studioDeliveries(
            handle: handle,
            scope: origin,
          )).single;
          expect(saved.id, response.id);
          expect(saved.digest, candidate.fingerprint);
          await expectLater(
            step('repair', rev: checked.revision, stamp: original.fingerprint),
            denied,
          );
          expect((await step('inspect')).revision, response.revision);
          stdout.writeln(
            'DIAGNOSIS $lang steps=2 trials=${response.trials} replay=denied writes=0',
          );
        }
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
              if (chain) '+    return max(amount, 0)',
              '+    return min(value, 250)',
              '+    return units * cents',
            ],
            'dart' => [
              '+int charge(int value) => min(value, 250);',
              '+int subtotal(int units, int cents) => units * cents;',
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
          final edits = switch (lang) {
            'python' => [
              {
                'key': 'src/pricing.py',
                'before': 'units + cents',
                'after': 'units * cents',
              },
              {
                'key': 'src/limit.py',
                'before': 'max(value, 250)',
                'after': 'min(value, 250)',
              },
              if (chain)
                {
                  'key': 'src/floor.py',
                  'before': 'min(amount, 0)',
                  'after': 'max(amount, 0)',
                },
            ],
            'typescript' => [
              {
                'key': 'src/pricing.ts',
                'before': 'units + cents',
                'after': 'units * cents',
              },
              {
                'key': 'src/limit.ts',
                'before': 'Math.max',
                'after': 'Math.min',
              },
            ],
            'dart' => [
              {
                'key': 'lib/pricing.dart',
                'before': 'units + cents',
                'after': 'units * cents',
              },
              {
                'key': 'lib/limit.dart',
                'before': 'max(value, 250)',
                'after': 'min(value, 250)',
              },
            ],
            _ => [
              {'key': 'src/product.rs', 'before': 'a + b', 'after': 'a * b'},
              {
                'key': 'src/sum.rs',
                'before': 'value.max',
                'after': 'value.min',
              },
            ],
          };
          final check = await run('check');
          final incomplete = await run(
            'patch_sources',
            ref: check.fingerprint,
            patch: jsonEncode([edits.first]),
          );
          expect(incomplete.phase, 'unresolved');
          expect(incomplete.diff, isEmpty);
          expect((await inspect()).patch, isEmpty);
          await expectLater(
            run(
              'apply',
              ref: incomplete.fingerprint,
              edit: editing.sessionToken,
            ),
            denied,
          );
          final proposal = await run(
            'patch_sources',
            ref: incomplete.fingerprint,
            patch: jsonEncode(edits),
          );
          expect(proposal.phase, 'proposed');
          expect(proposal.diff, candidate.diff);
          expect(proposal.recheckedPassed, 3);
          expect(proposal.attempts, 1);
          expect((await inspect()).patch, isEmpty);
          stdout.writeln(
            'SOURCE_PATCH $lang files=${edits.length} trials=${candidate.attempts} tests=3 invalid=denied partial=unresolved proposed=verified approval=separate',
          );
        }
        stdout.writeln(
          'LANGUAGE_DESK $lang baseline=2 failed verified=${coupled ? 3 : 2} coupled=$coupled stale=denied unapproved=denied replay=denied rollback=true',
        );
      } on BridgeError catch (e) {
        stdout.writeln('BRIDGE_FAILED $lang ${e.code}');
        rethrow;
      } finally {
        if (id != null) await closeProjectDesk(handle: handle, session: id);
        process.kill();
        await process.exitCode.timeout(const Duration(seconds: 5));
        final log = await errors;
        if (log.contains('未完成')) {
          stdout.writeln(
            log.substring(log.length > 650 ? log.length - 650 : 0),
          );
        }
        await revokeWorkspace(
          handle: handle,
          workspaceId: grant.workspaceId,
          expectedVersion: grant.permissionVersion,
        );
      }
    }, timeout: const Timeout(Duration(minutes: 4)));
  }
}
