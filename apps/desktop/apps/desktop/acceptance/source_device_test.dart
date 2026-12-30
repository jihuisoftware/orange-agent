// scripts/source_repair_fixture.py or the single-use --source-repair trial.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/owned_model.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart' as node;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('package repair survives restart and has separate write and restore approvals', () async {
    final env = Platform.environment;
    final codex = env['OA_SOURCE_ENGINE'] != 'orange';
    final root = env['ORANGE_OWNED_FIXTURE']!, phase = env['OA_BATCH_PHASE']!;
    expect(phase, anyOf('preflight', 'start', 'resume'));
    expect(
      root,
      matches(RegExp(r'^/private/tmp/oa-source-repair-[a-zA-Z0-9_-]+$')),
    );
    final path = '$root/order';
    expect(Directory(path).resolveSymbolicLinksSync(), path);
    final original = <String, String>{
      'line': 'def line_total(quantity, unit_price):\n    return quantity\n',
      'discount': 'def amount_due(subtotal, discount):\n    return subtotal\n',
    };
    File file(String name) => File('$path/src/$name.py');
    Map<String, String> read() => {
      for (final name in original.keys) name: file(name).readAsStringSync(),
    };
    expect(read(), original);
    final preflight = phase == 'preflight', resume = phase == 'resume';
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_OWNED_BRIDGE']!),
    );
    final h = (await openPersonalProfile('$root/client')).handle;
    var stage = 'pair';
    Matcher denied([String? code]) => throwsA(
      code == null
          ? isA<BridgeError>()
          : isA<BridgeError>().having((e) => e.code, 'code', code),
    );
    try {
      if (phase == 'start') {
        final offer = File('$root/pair.json').readAsStringSync();
        final data = jsonDecode(offer);
        expect(data['model_sha256'], LocalWeights.nine);
        expect(data['endpoint'], startsWith('https://127.0.0.1:'));
        final pair = await node.reviewOwnedModelPair(
          handle: h,
          offerJson: offer,
        );
        await node.confirmOwnedAction(
          handle: h,
          reviewId: pair.reviewId,
          digest: pair.digest,
        );
      }
      final devices = await node.listOwnedDevices(handle: h);
      final peer = preflight
          ? '00000000-0000-4000-8000-000000000001'
          : devices.single.peer;
      if (preflight) {
        expect(devices, isEmpty);
      } else {
        expect(devices.single.modelSha256, LocalWeights.nine);
      }
      final w = await authorizeWorkspace(
        handle: h,
        requestId: 'checked-price-$phase',
        selectedDirectory: path,
      );
      final scope = HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      );
      final project = resume
          ? (await studioProjects(handle: h))
                .singleWhere((p) => p.workspaceId == w.workspaceId)
                .id
          : await createStudioProject(
              handle: h,
              title: 'Invoice example',
              workspace: scope,
            );
      final child = await Process.start(
        env['ORANGE_BATCH_RUNNER']!,
        ['desk', path],
        workingDirectory: root,
        includeParentEnvironment: false,
        environment: {
          'HOME': '$root/runner',
          'PATH': '/usr/bin:/bin',
          'ORANGE_PYTHON': env['ORANGE_PYTHON']!,
        },
      );
      final code = Completer<String>();
      child.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((v) {
            if (v.startsWith('OA1-') && !code.isCompleted) code.complete(v);
          });
      child.stderr.drain<void>();
      await child.stdin.close();
      String? active;
      try {
        final link = await pairProjectDesk(
          handle: h,
          scope: scope,
          code: await code.future.timeout(const Duration(seconds: 12)),
        );
        active = link.id;
        expect(link.language, 'python');
        Future<ProjectReportView> action(
          String op, {
          String ref = '',
          String? edit,
        }) => runProjectDesk(
          handle: h,
          request: ProjectDeskRequest(
            scope: scope,
            session: link.id,
            operation: op,
            reviewed: ref,
            goal: '',
            declarations: '',
            editingToken: edit,
          ),
        );
        stage = 'check';
        final base = await action('check');
        expect([base.phase, base.passed, base.failed], ['checked', 1, 2]);
        const goal =
            'Calculate line_total as quantity times unit_price. Calculate amount_due as subtotal minus discount. Fix both expressions.';
        ProjectRepairRequest req([String text = goal]) => ProjectRepairRequest(
          project: project,
          scope: scope,
          session: link.id,
          reviewed: base.fingerprint,
          objective: text,
        );
        Future<ProjectRepairStatus?> status() =>
            projectRepairStatus(handle: h, request: req());
        Future<node.OwnedReview> preview() => codex
            ? reviewCodexDeviceRepairV2(handle: h, request: req(), peer: peer)
            : reviewProjectRepair(handle: h, request: req(), peer: peer);
        Future<void> submit(node.OwnedReview v) => node.confirmOwnedAction(
          handle: h,
          reviewId: v.reviewId,
          digest: v.digest,
        );
        Future<List<node.OwnedTask>> tasks() =>
            node.listOwnedTasks(handle: h, peer: peer);
        await expectLater(
          reviewProjectRepair(
            handle: h,
            request: req('[local-only] $goal'),
            peer: peer,
          ),
          denied('TEXT_LOCAL_ONLY'),
        );
        if (preflight) {
          stage = 'preflight';
          await expectLater(preview(), denied('OWNED_CHANGED'));
          expect(await status(), isNull);
          debugPrint(
            'SOURCE_PREFLIGHT ${codex ? "codex" : "orange"}=checked peer=absent private=denied baseline=1/3 calls=0',
          );
          return;
        }
        if (!resume) {
          expect(await status(), isNull);
          stage = 'change';
          final first = await reviewProjectRepair(
            handle: h,
            request: req(),
            peer: peer,
          );
          file('line').writeAsStringSync('${original['line']}# changed\n');
          try {
            await expectLater(submit(first), denied('PROJECT_CHANGED'));
          } finally {
            file('line').writeAsStringSync(original['line']!);
          }
          expect(await status(), isNull);
          expect(await tasks(), isEmpty);
          stage = codex ? 'codex-preview' : 'orange-preview';
          final view = await preview();
          expect(view.question, first.question);
          expect(view.modelSha256, LocalWeights.nine);
          expect(view.outputLimit, 512);
          expect(view.question, contains('line_total(quantity, unit_price)'));
          expect(view.question, contains('amount_due(subtotal, discount)'));
          expect(view.question, isNot(contains('private_fixture')));
          expect(view.question, isNot(contains('.py')));
          expect(view.question, contains('310'));
          expect(view.question, isNot(contains('713')));
          expect('Checks:'.allMatches(view.question!).length, 2);
          expect('310'.allMatches(view.question!).length, 1);
          stage = 'submit-once';
          await submit(view);
          await expectLater(submit(view), denied());
          expect((await status())!.task, view.reviewId);
          expect((await tasks()).single.id, view.reviewId);
          expect(read(), original);
          debugPrint(
            'SOURCE_DEVICE confirmed=1 stale=denied duplicate=denied writes=0',
          );
          return;
        }
        stage = 'reconnect';
        final pending = (await status())!;
        expect(
          [pending.phase, pending.used, pending.budget],
          ['waiting', 1, 3],
        );
        await expectLater(preview(), denied('REPAIR_PENDING'));
        expect((await tasks()).single.id, pending.task);
        Future<ProjectReportView?> receive() =>
            resolveProjectRepair(handle: h, request: req(), task: pending.task);
        stage = 'read-and-verify';
        final timer = Stopwatch()..start();
        ProjectReportView? result;
        while (result == null && timer.elapsed < const Duration(seconds: 125)) {
          result = await receive();
          if (result == null) {
            await Future<void>.delayed(const Duration(milliseconds: 500));
          }
        }
        expect(result, isNotNull);
        final proposal = result!;
        expect(
          [proposal.phase, proposal.recheckedPassed, proposal.recheckedFailed],
          ['proposed', 3, 0],
        );
        if (codex) {
          final detailed = proposal.caseResults!;
          expect(detailed.length, 3);
          expect(detailed.where((v) => !v.before && v.after).length, 2);
          expect(detailed.every((v) => v.after), isTrue);
          expect(detailed.map((v) => v.label).toSet(), {
            'test_order',
            'test_without_discount',
            'test_empty',
          });
          expect(proposal.attempts, inInclusiveRange(1, 8));
          final checked = await action('validate', ref: proposal.fingerprint);
          expect(checked.caseResults, detailed);
          debugPrint(
            'CODEX_EVIDENCE tests=3 repaired=2 preserved=1 trials=${proposal.attempts} review=verified',
          );
        }
        expect(proposal.diff, contains('src/line.py'));
        expect(proposal.diff, contains('src/discount.py'));
        expect(proposal.diff, isNot(contains('private.py')));
        await expectLater(receive(), denied());
        await expectLater(
          action('apply', ref: proposal.fingerprint),
          denied('DESK_NEED_EDIT'),
        );
        expect(read(), original);
        stage = 'review-apply';
        final editing = await authorizeEditingAccess(
          handle: h,
          workspaceId: w.workspaceId,
          requestId: 'isolated-approval',
          selectedDirectory: path,
        );
        final applied = await action(
          'apply',
          ref: proposal.fingerprint,
          edit: editing.sessionToken,
        );
        expect([applied.phase, applied.recheckedPassed], ['applied', 3]);
        for (final name in original.keys) {
          expect(read()[name], isNot(original[name]));
        }
        stage = 'restore';
        final restored = await action(
          'rollback',
          ref: applied.fingerprint,
          edit: editing.sessionToken,
        );
        expect([restored.phase, restored.recheckedFailed], ['reverted', 2]);
        expect(read(), original);
        final task = (await tasks()).single;
        expect(task.id, pending.task);
        expect(task.phase, 'completed');
        await node.forgetOwnedTask(handle: h, peer: peer, id: task.id);
        await node.revokeOwnedDevice(handle: h, peer: peer);
        debugPrint(
          'SOURCE_DEVICE recovered=1 codex=$codex submissions=1 files=2 tests=3 replay=denied unapproved=denied rollback=true',
        );
      } catch (_) {
        // Only a terminal receipt from the isolated synthetic trial is safe
        // to discard. Never issue another call after a timeout or unknown.
        if (resume) {
          final rows = await node.listOwnedTasks(handle: h, peer: peer);
          if (rows.length == 1 &&
              const {
                'completed',
                'cancelled',
                'failed',
              }.contains(rows.single.phase)) {
            final row = await node.inspectOwnedTask(
              handle: h,
              peer: peer,
              id: rows.single.id,
            );
            final text = row.result?.trim() ?? '';
            final shape = text.startsWith('[')
                ? 'array'
                : text.startsWith('{')
                ? 'object'
                : text.startsWith('`')
                ? 'fence'
                : 'other';
            await node.forgetOwnedTask(handle: h, peer: peer, id: row.id);
            await node.revokeOwnedDevice(handle: h, peer: peer);
            debugPrint(
              'SOURCE_DEVICE cleanup=terminal shape=$shape bytes=${utf8.encode(text).length}',
            );
          }
        }
        rethrow;
      } finally {
        if (active != null) await closeProjectDesk(handle: h, session: active);
        child.kill();
        await child.exitCode.timeout(const Duration(seconds: 8));
      }
      await revokeWorkspace(
        handle: h,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      );
    } on BridgeError catch (e) {
      debugPrint('DEVICE_FAILURE stage=$stage code=${e.code}');
      rethrow;
    } finally {
      await closeHost(handle: h);
      RustLib.dispose();
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
