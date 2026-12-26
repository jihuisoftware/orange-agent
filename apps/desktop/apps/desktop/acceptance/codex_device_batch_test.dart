// Synthetic, isolated two-process rehearsal. No writing grant or user project.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/codex_repair_loop.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'paired Codex steps resume original claim and correct the failing file',
    () async {
      final env = Platform.environment;
      final root = env['ORANGE_OWNED_FIXTURE']!;
      expect(
        root,
        matches(RegExp(r'^/private/tmp/oa-chat-test-[a-zA-Z0-9_-]+$')),
      );
      final resume = env['OA_BATCH_PHASE'] == 'resume';
      expect(env['OA_BATCH_PHASE'], anyOf('start', 'resume'));
      await RustLib.init(
        externalLibrary: ExternalLibrary.open(env['ORANGE_OWNED_BRIDGE']!),
      );
      final handle = (await openPersonalProfile('$root/client')).handle;
      var stage = 'pair';
      try {
        if (!resume) {
          final raw = File('$root/pair.json').readAsStringSync();
          final offer = jsonDecode(raw);
          expect(offer['endpoint'], startsWith('https://127.0.0.1:'));
          expect(offer['model_sha256'], LocalWeights.nine);
          final pair = await node.reviewOwnedModelPair(
            handle: handle,
            offerJson: raw,
          );
          await node.confirmOwnedAction(
            handle: handle,
            reviewId: pair.reviewId,
            digest: pair.digest,
          );
        }
        final device = (await node.listOwnedDevices(handle: handle)).single;
        expect(device.modelSha256, LocalWeights.nine);
        stage = 'baseline';
        final dir = '$root/batch-repo';

        final sessionFile = File('$root/batch-project');
        final grant = await authorizeWorkspace(
          handle: handle,
          requestId: 'read-$stage',
          selectedDirectory: dir,
        );
        final scope = HostWorkspaceRef(
          workspaceId: grant.workspaceId,
          permissionVersion: grant.permissionVersion,
          sessionToken: grant.sessionToken!,
        );
        final project = resume
            ? sessionFile.readAsStringSync()
            : await createStudioProject(
                handle: handle,
                title: 'Batch example',
                workspace: scope,
              );
        final proc = await Process.start(
          env['ORANGE_BATCH_RUNNER']!,
          ['desk', dir],
          workingDirectory: root,
          includeParentEnvironment: false,
          environment: {
            'HOME': '$root/batch-home',
            'PATH': '/usr/bin:/bin',
            'ORANGE_DART': env['ORANGE_DART']!,
            'PUB_CACHE': env['PUB_CACHE']!,
          },
        );
        final pair = Completer<String>();
        proc.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen((line) {
              if (line.startsWith('OA1-') && !pair.isCompleted) {
                pair.complete(line);
              }
            });
        proc.stderr.drain<void>();
        await proc.stdin.close();
        String? linked;
        try {
          final desk = await pairProjectDesk(
            handle: handle,
            scope: scope,
            code: await pair.future.timeout(const Duration(seconds: 15)),
          );
          linked = desk.id;
          Future<ProjectReportView> operation(
            String op, {
            String reviewed = '',
            String draft = '',
            String? edit,
          }) => runProjectDesk(
            handle: handle,
            request: ProjectDeskRequest(
              scope: scope,
              session: desk.id,
              operation: op,
              goal: op == 'check_set' ? 'test/math_test.dart' : '',
              declarations: draft,
              reviewed: reviewed,
              editingToken: edit,
            ),
          );
          var report = await operation('check_set');
          expect(
            [report.phase, report.passed, report.failed],
            ['checked', 1, 3],
          );

          const paths = ['lib/add.dart', 'lib/combine.dart'];
          final files = [for (final name in paths) File('$dir/$name')];
          final original = [for (final f in files) f.readAsStringSync()];
          expect(original, [
            'int add(int a, int b) => a - b;',
            'int combine(int a, int b) => a - b;',
          ]);
          const goal = 'Return the sum of a and b.';
          final denied = throwsA(isA<BridgeError>());
          CodexRepairPlan? plan;
          CodexRepairCommand cmd(
            String action, {
            int index = 0,
            List<CodexRepairChoice> choices = const [],
          }) => CodexRepairCommand(
            context: ProjectRepairRequest(
              scope: scope,
              project: project,
              session: desk.id,
              reviewed: report.fingerprint,
              objective: action == 'plan' ? goal : '',
            ),
            action: action,
            choices: choices,
            revision: plan?.revision ?? '',
            index: index,
            devicePeer: action == 'create' ? device.peer : null,
          );
          Future<CodexRepairPlan> call(
            String action, {
            List<CodexRepairChoice> choices = const [],
          }) async => (await codexRepairBatch(
            handle: handle,
            command: cmd(action, choices: choices),
          ))!;
          Future<node.OwnedReview> preview(int i, {bool fix = false}) async {
            stage = 'preview-$i';
            final step = await reviewCodexBatchStep(
              handle: handle,
              command: cmd(fix ? 'feedback' : 'step', index: i),
            );
            expect(step.peer, device.peer);
            expect(step.modelSha256, LocalWeights.nine);
            expect(step.outputLimit, 128);
            expect(step.question, contains(original[i]));
            expect(step.question, isNot(contains(original[1 - i])));
            expect(step.question, isNot(contains('lib/')));
            expect(step.question, isNot(contains('math_test.dart')));
            if (fix) expect(step.question, contains('product'));
            return step;
          }

          Future<void> send(node.OwnedReview step) => node.confirmOwnedAction(
            handle: handle,
            reviewId: step.reviewId,
            digest: step.digest,
          );
          Future<void> dispatch(int index, {bool fix = false}) async {
            final step = await preview(index, fix: fix);
            stage = 'commit-$index';
            final used = plan!.used;
            await send(step);
            await expectLater(send(step), denied);
            plan = await call('load');
            expect(plan!.deviceTask, step.reviewId);
            expect(plan!.used, used + 1);
            await expectLater(preview(index), denied);
            expect(files.map((f) => f.readAsStringSync()), original);
          }

          Future<void> collect(int i) async {
            stage = 'recover-$i';
            final attempts = plan!.used;
            final id = plan!.deviceTask;
            expect(id, isNotNull);
            final end = DateTime.now().add(const Duration(seconds: 80));
            do {
              plan = await call('sync_device');
              if (plan!.deviceTask == null) break;
              expect(plan!.deviceTask, id);
              await Future<void>.delayed(const Duration(seconds: 1));
            } while (DateTime.now().isBefore(end));
            expect(plan!.deviceTask, isNull);
            expect(plan!.used, attempts);
            expect(plan!.steps[i].phase, 'proposed');
            await expectLater(call('sync_device'), denied);
          }

          if (!resume) {
            stage = 'create';
            sessionFile.writeAsStringSync(project);
            final split = await call('plan');
            expect(split.steps.map((s) => s.choice.path), paths);
            plan = await call(
              'create',
              choices: split.steps.map((s) => s.choice).toList(),
            );
            expect(plan!.devicePeer, device.peer);
            final cancelled = await preview(0);
            await node.discardOwnedReview(
              handle: handle,
              reviewId: cancelled.reviewId,
            );
            await expectLater(send(cancelled), denied);
            final stale = await preview(0);
            try {
              files.last.writeAsStringSync('${original.last}\n');
              await expectLater(send(stale), denied);
            } finally {
              files.last.writeAsStringSync(original.last);
            }
            expect((await call('load')).used, 0);
            expect(
              await node.listOwnedTasks(handle: handle, peer: device.peer),
              isEmpty,
            );
            await dispatch(0);
            File('$root/claim').writeAsStringSync(plan!.deviceTask!);
            debugPrint(
              'BATCH_DEVICE held=1 cancelled=denied changed_file=denied',
            );
            return;
          }
          stage = 'reopen';
          plan = await call('load');
          expect(plan!.deviceTask, File('$root/claim').readAsStringSync());
          await collect(0);
          final first = plan!.steps.first;
          await dispatch(1);
          await collect(1);
          Future<void> check() async {
            final loop = CodexRepairLoop(
              gateway: ChatGateway(handle),
              task: cmd('draft').context,
              plan: plan!,
              status: (_) {},
              checkDraft: (_, draft) async {
                expect((jsonDecode(draft) as List).length, 2);
              },
            );
            report = await loop.run();
            expect(loop.runs, 1);
            expect(loop.plan.used, plan!.used);
            expect(loop.plan.revision, plan!.revision);
            expect(files.map((f) => f.readAsStringSync()), original);
          }

          stage = 'recheck';
          await check();
          expect(report.phase, 'unresolved');
          // Only successful candidates have a verified report. Rejected
          // candidates carry the actual failing case IDs bound to the patch.
          expect(report.recheckedFailed, isNull);
          final failure = RegExp(
            r'^candidate rejected\norange-test [a-f0-9]{64} ([a-f0-9,]+)\n',
          ).firstMatch(report.diagnostics);
          final failed = failure!.group(1)!.split(',');
          expect(
            failed,
            unorderedEquals([
              for (final title in ['product', 'product: signed inputs'])
                sha256
                    .convert(utf8.encode('test/math_test.dart::$title'))
                    .toString(),
            ]),
          );
          await dispatch(1, fix: true);
          await collect(1);
          expect(plan!.steps.first, first);
          expect(plan!.steps.map((s) => s.attempts), [1, 2]);
          stage = 'fixed';
          await check();
          expect(
            [report.phase, report.recheckedPassed, report.recheckedFailed],
            ['proposed', 4, 0],
          );
          await expectLater(
            operation('apply', reviewed: report.fingerprint),
            denied,
          );
          expect(files.map((f) => f.readAsStringSync()), original);
          final tasks = await node.listOwnedTasks(
            handle: handle,
            peer: device.peer,
          );
          expect(tasks.length, 3);
          for (final task in tasks) {
            await node.forgetOwnedTask(
              handle: handle,
              peer: device.peer,
              id: task.id,
            );
          }
          await node.revokeOwnedDevice(handle: handle, peer: device.peer);
          await revokeWorkspace(
            handle: handle,
            workspaceId: grant.workspaceId,
            expectedVersion: grant.permissionVersion,
          );
          await expectLater(call('load'), denied);
          debugPrint(
            'BATCH_DEVICE recovered=1 submissions=3 retained=1 revised=1 passed=4 failed=0 unapproved=denied writes=0',
          );
        } finally {
          if (linked != null) {
            try {
              await closeProjectDesk(handle: handle, session: linked);
            } on BridgeError catch (e) {
              if (e.code != 'DESK_DISCONNECTED') rethrow;
            }
          }
          try {
            await proc.exitCode.timeout(const Duration(seconds: 5));
          } on TimeoutException {
            proc.kill();
            await proc.exitCode;
            fail('Desk did not exit');
          }
        }
      } on BridgeError catch (e) {
        debugPrint('DEVICE_FAILURE stage=$stage code=${e.code}');
        rethrow;
      } finally {
        await closeHost(handle: handle);
        RustLib.dispose();
      }
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );
}
