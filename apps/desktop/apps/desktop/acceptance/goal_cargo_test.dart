// Four independent native clients, a real 0.5B helper and a private KVM node.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment,
      base = Platform.environment['ORANGE_RUN_ROOT']!;
  final stage = env['ORANGE_RUN_STAGE']!,
      expected = env['ORANGE_TEST_VERDICT']!;
  final root = '$base/domain';
  final sourceCase = env['ORANGE_UTILITIES_TASK'] != null;
  final application = env['ORANGE_APP_CASE'] == '1';
  final scheduled = env['ORANGE_SYNC_GOAL'] == '1';
  final threeFiles = env['ORANGE_ZH_REPLAN'] == '1';
  final watching = stage == 'watch' || stage == 'offline';
  final withPlatformCase = expected != 'passed';
  final testCount =
      (threeFiles
          ? 20
          : application
          ? 17
          : sourceCase
          ? 14
          : 3) +
      (withPlatformCase ? 1 : 0);
  final record = File('$base/goal-ticket');
  late String handle, secret;
  late WorkspaceView w;
  late HostWorkspaceRef scope;
  late Process helper;
  late OwnedDevice device;
  late ProjectDeskView desk;
  Future<ProjectReportView> action(
    String op, {
    String? revision,
    String reviewed = '',
    String? edit,
    String? add,
  }) => runProjectDesk(
    handle: handle,
    request: ProjectDeskRequest(
      scope: scope,
      session: desk.id,
      operation: op,
      goal: '',
      declarations: '',
      goalRevision: revision,
      reviewed: reviewed,
      editingToken: edit,
      creationToken: add,
    ),
  );
  Future<ProjectGoalView?> manage(
    String op, {
    String revision = '',
    String checked = '',
  }) => projectGoalV2(
    handle: handle,
    command: ProjectGoalCommand(
      scope: scope,
      session: desk.id,
      action: op,
      revision: revision,
      checked: checked,
      budget: threeFiles ? 9 : 6,
      objective: op == 'create'
          ? env['ORANGE_UTILITIES_TASK'] ?? 'normalize must trim surrounding whitespace and lowercase the input. word_count counts words with split_whitespace().'
          : '',
      declarations: op == 'create' && !sourceCase
          ? 'src/labels.rs | pub fn normalize(s: &str) -> String;'
          : '',
    ),
  );
  Future<ProjectGoalView> goal() async => (await manage('load'))!;
  Future<ProjectGoalView> configure(
    ProjectGoalView g,
    String op, {
    bool linux = true,
  }) => configureProjectSchedule(
    handle: handle,
    command: ProjectScheduleCommand(
      scope: scope,
      session: desk.id,
      revision: g.revision,
      action: op,
      delaySeconds: 0,
      includeReview: true,
      requireLinux: linux,
      confirmation: g.schedule?.confirmation ?? '',
    ),
  );
  Future<ProjectGoalView> sync(ProjectGoalView g, {String? proof}) =>
      syncProjectSchedule(
        handle: handle,
        scope: scope,
        session: desk.id,
        revision: g.revision,
        confirmation: proof ?? g.schedule!.confirmation,
      );
  Future<ProjectReportView> tick(ProjectGoalView g) => action(
    'scheduled',
    revision: g.revision,
    reviewed: g.schedule!.confirmation,
  );
  Future<void> denied(Future<Object?> call, [String? code]) => expectLater(
    call,
    throwsA(
      code == null
          ? isA<BridgeError>()
          : isA<BridgeError>().having((e) => e.code, 'code', code),
    ),
  );
  Future<ProjectReportView> write(
    String op,
    String revision,
    String fingerprint,
  ) async {
    final edit = await authorizeEditingAccess(
      handle: handle,
      workspaceId: w.workspaceId,
      requestId: 'edit-$stage',
      selectedDirectory: root,
    );
    final create = sourceCase
        ? null
        : await authorizeCreationAccess(
            handle: handle,
            workspaceId: w.workspaceId,
            requestId: 'add-$stage',
            selectedDirectory: root,
          );
    return action(
      op,
      revision: revision,
      reviewed: fingerprint,
      edit: edit.sessionToken,
      add: create?.sessionToken,
    );
  }

  Future<List<VirtualProject>> history() =>
      listVirtualProjects(handle: handle, peer: device.peer);
  Future<VirtualProject> read(String id) =>
      readVirtualProject(handle: handle, id: id, scope: scope);
  Future<VirtualProject> execute(VirtualProject r) => executeVirtualProject(
    handle: handle,
    id: r.id,
    scope: scope,
    approval: r.approval!,
  );
  Future<void> drift(Future<Object?> Function() invoke) async {
    final file = File(
          application
              ? '$root/tests/rules.rs'
              : sourceCase
              ? '$root/utils/elapsed/tests/limits.rs'
              : '$root/tests/behavior.rs',
        ),
        old = fileBytes(file.path);
    file.writeAsBytesSync([...old, 10]);
    try {
      await denied(invoke());
    } finally {
      file.writeAsBytesSync(old);
    }
  }

  Future<void> restore(String revision) async {
    final rest = await action('review', revision: revision);
    final undo = await write(
      'rollback',
      (await goal()).revision,
      rest.fingerprint,
    );
    expect(undo.phase, 'reverted');
    await revokeWorkspace(
      handle: handle,
      workspaceId: w.workspaceId,
      expectedVersion: w.permissionVersion,
    );
    await denied(goal());
  }

  setUpAll(() async {
    expect(base, matches(RegExp(r'^/private/tmp/oa-vm-ui-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_RUN_BRIDGE']!),
    );
    handle = (await initializeHost(applicationDataDirectory: '$base/client'))
        .handle;
    if (stage == 'create') {
      final r = await reviewOwnedModelPair(
        handle: handle,
        offerJson: File('$base/pair.json').readAsStringSync(),
      );
      expect(r.device, env['ORANGE_RUN_DEVICE']);
      expect(r.endpoint, env['ORANGE_RUN_ENDPOINT']);
      await confirmOwnedAction(
        handle: handle,
        reviewId: r.reviewId,
        digest: r.digest,
      );
    }
    if (stage != 'prepare') {
      device = (await listOwnedDevices(handle: handle)).single;
      expect(device.device, env['ORANGE_RUN_DEVICE']);
    }
    w = await authorizeWorkspace(
      handle: handle,
      requestId: 'workspace-$stage',
      selectedDirectory: root,
    );
    scope = HostWorkspaceRef(
      workspaceId: w.workspaceId,
      permissionVersion: w.permissionVersion,
      sessionToken: w.sessionToken!,
    );
    helper = await Process.start(
      env['ORANGE_GOAL_RUNNER']!,
      ['desk', root],
      workingDirectory: base,
      environment: {
        'HOME': '$base/companion',
        'ORANGE_CODER_GGUF':
            stage == 'prepare' ||
                (scheduled && stage == 'collect' && expected == 'passed')
            ? env['ORANGE_CODER_GGUF']!
            : '$base/missing',
      },
    );
    final key = Completer<String>();
    helper.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((row) {
          if (row.startsWith('OA1-') && !key.isCompleted) {
            key.complete(row);
          }
        });
    helper.stderr.listen((_) {});
    await helper.stdin.close();
    secret = await key.future.timeout(const Duration(seconds: 12));
    if (stage != 'create' && !watching) {
      desk = await pairProjectDesk(handle: handle, scope: scope, code: secret);
    }
  });
  tearDownAll(() async {
    await closeHost(handle: handle);
    RustLib.dispose();
    try {
      await helper.exitCode.timeout(const Duration(seconds: 4));
    } on TimeoutException {
      helper.kill();
      await helper.exitCode;
      fail('helper did not stop');
    }
  });
  if (stage == 'prepare') {
    test('verify locally with no paired device', () async {
      final baseline = await action('check');
      if (sourceCase) {
        expect(baseline.failed, threeFiles ? 3 : 1);
        expect(baseline.passed, testCount - (threeFiles ? 3 : 1));
        expect(
          baseline.diagnostics,
          contains(application ? 'tests::boundary' : 'duration_must_not_wrap'),
        );
        if (withPlatformCase) {
          expect(baseline.diagnostics, contains('test same_case ... ok'));
        }
      }
      var g = (await manage('create', checked: baseline.fingerprint))!;
      if (scheduled) {
        final draft = await configure(g, 'draft');
        expect(draft.linuxRequired, isFalse);
        final enabled = await configure(draft, 'enable');
        final cancelled = await configure(enabled, 'cancel');
        expect(cancelled.linuxRequired, isTrue);
        await denied(configure(cancelled, 'draft', linux: false));
        g = await configure(await configure(cancelled, 'draft'), 'enable');
        expect(g.schedule!.codingLimit, threeFiles ? 6 : 3);
        expect(g.schedule!.next, 'generate');
      }
      final candidate = scheduled
          ? await tick(g)
          : await action('generate', revision: g.revision);
      expect(candidate.phase, 'proposed');
      if (sourceCase) {
        expect(candidate.coding!.created, isEmpty);
        expect(
          candidate.coding!.steps.last.path,
          application && !threeFiles
              ? 'src/main.rs'
              : 'utils/elapsed/src/lib.rs',
        );
        expect(
          candidate.coding!.steps.last.symbol,
          application && !threeFiles ? 'cap_minutes' : 'format_duration',
        );
        expect(candidate.coding!.steps.last.state, 'verified');
        expect(candidate.recheckedPassed, testCount);
        expect(candidate.recheckedFailed, 0);
        if (threeFiles) {
          final trace = candidate.coding!;
          expect(trace.goal, env['ORANGE_UTILITIES_TASK']);
          expect(trace.steps.map((s) => s.method), [
            'model',
            'model',
            'model',
            'model_text',
            'model_conversion',
            'model_conversion',
          ]);
          expect(trace.steps.skip(3).map((s) => s.path), [
            'query/src/lib.rs',
            'src/main.rs',
            'utils/elapsed/src/lib.rs',
          ]);
          expect(trace.steps.skip(3).map((s) => s.passed), [
            testCount - 2,
            testCount - 1,
            testCount,
          ]);
          expect((await goal()).used, 6);
          debugPrint('REPLAN_REMOTE files=3 coding=6 reviewReserved=3 rules=0');
        }
        debugPrint(
          'UTILITIES_PROPOSAL method=${candidate.coding!.steps.last.method} trials=${candidate.attempts}',
        );
      } else {
        expect(candidate.coding!.created.single.path, 'src/labels.rs');
      }
      final sent = await write(
        'apply',
        (await goal()).revision,
        candidate.fingerprint,
      );
      expect(sent.phase, 'applied');
      final testPlan = await goal();
      final tested = scheduled
          ? await tick(testPlan)
          : await action('verify', revision: testPlan.revision);
      final current = await goal();
      if (scheduled) {
        expect(current.linuxRequired, isTrue);
        expect(current.schedule!.state, 'select_device');
        expect(current.assessment, isNull);
        await denied(tick(current));
        await denied(
          manage('accept', revision: current.revision),
          'PROJECT_GOAL_REMOTE_REQUIRED',
        );
        debugPrint(
          'SYNC_GATE required=true sticky=true automaticWrite=false noLocalAcceptance=true',
        );
      }
      expect(current.stage, 'verified');
      expect(current.remote, isNull);
      expect(current.verifiedPassed, testCount);
      expect(tested.passed, current.verifiedPassed);
      record.writeAsStringSync(
        jsonEncode({
          'revision': current.revision,
          'used': current.used,
          'suite': current.suite,
        }),
      );
      debugPrint('GOAL_LOCAL verified=${current.verifiedPassed} remote=false');
    }, timeout: const Timeout(Duration(minutes: 4)));
  } else if (stage == 'create' || watching) {
    testWidgets('select goal and approve upload in the workbench', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(940, 850);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Finder key(String v) => find.byKey(ValueKey(v));
      Future<void> wait(Finder f) async {
        final end = DateTime.now().add(const Duration(seconds: 18));
        while (f.evaluate().isEmpty) {
          if (DateTime.now().isAfter(end)) {
            fail('missing $f');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await t.pump(
            watching
                ? const Duration(milliseconds: 500)
                : const Duration(milliseconds: 60),
          );
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      final saved = jsonDecode(record.readAsStringSync());
      if (!watching) {
        await t.runAsync(() async {
          Future<VirtualProject> preview(String rev) => reviewGoalCargo(
            handle: handle,
            scope: scope,
            peer: device.peer,
            goalRevision: rev,
            delaySeconds: 30,
          );
          await denied(preview('wrong'));
          final stale = await preview(saved['revision']);
          await drift(
            () => transferVirtualProject(
              handle: handle,
              id: stale.id,
              approval: stale.approval!,
            ),
          );
          expect(await history(), isEmpty);
        });
      }
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: ProjectReportPanel(
                gateway: ChatGateway(handle),
                workspaces: [w],
                initialWorkspace: w,
              ),
            ),
          ),
        ),
      );
      await t.enterText(key('desk-key'), secret);
      await tap(key('desk-pair'));
      if (watching) {
        await wait(key('schedule-enable'));
        expect(find.textContaining('重新配对后需再次确认'), findsOneWidget);
        expect(key('plan-accept'), findsNothing);
        expect(key('roles-approve'), findsNothing);
        await tap(key('schedule-enable'));
        if (stage == 'offline') {
          await wait(key('resume-sync'));
          expect(find.textContaining('连续 3 次'), findsOneWidget);
          expect(find.textContaining('报告摘要'), findsNothing);
          expect(key('roles-approve'), findsNothing);
          expect(key('plan-accept'), findsNothing);
          expect((await t.runAsync(history))!.single.id, saved['id']);
          debugPrint(
            'SYNC_OFFLINE bounded=3 original=true hidden=true noCommit=true',
          );
        } else {
          if (expected == 'passed') {
            await wait(key('roles-approve'));
            expect(key('roles-run'), findsNothing);
            expect(find.textContaining('测试名称和数量均一致'), findsOneWidget);
          } else {
            await wait(
              find.textContaining(
                expected == 'mismatch' ? '测试清单与本机不一致' : '未通过，无法验收',
              ),
            );
            expect(key('roles-options'), findsNothing);
            expect(key('roles-approve'), findsNothing);
          }
          expect(
            find.textContaining(env['ORANGE_EXPECTED_REPORT']!),
            findsOneWidget,
          );
          expect(key('plan-accept'), findsNothing);
          expect((await t.runAsync(history))!.single.id, saved['id']);
          debugPrint(
            'SYNC_UI original=true matched=${expected == 'passed'} accepted=false reviewed=false',
          );
        }
        await t.pumpWidget(const SizedBox());
        return;
      }
      await tap(key('plan-remote'));
      await tap(key('plan-device-${device.peer}'));
      await tap(find.text('批准后立即排队'));
      await tap(find.text('预览生成 30 秒后').last);
      await tap(find.text('核对清单并预览'));
      await wait(find.text('仅批准上传副本'));
      expect(
        find.textContaining(
          application
              ? 'query/src/main.rs ·'
              : sourceCase
              ? 'utils/elapsed/src/lib.rs ·'
              : 'src/labels.rs ·',
        ),
        findsOneWidget,
      );
      expect(find.textContaining('.env'), findsNothing);
      expect(find.textContaining(env['ORANGE_RUST_PIN']!), findsOneWidget);
      expect(find.text('批准运行 Cargo 测试'), findsNothing);
      await tap(find.text('仅批准上传副本'));
      await wait(find.text('批准运行 Cargo 测试'));
      final row = (await t.runAsync(history))!.single;
      expect(row.state, 'ready');
      expect(row.files, isEmpty);
      expect(row.testLog, isNull);
      saved['id'] = row.id;
      saved['proof'] = row.fingerprint;
      record.writeAsStringSync(jsonEncode(saved));
      await tap(find.byTooltip('关闭隔离工作区'));
      await wait(find.textContaining('上传完成，仍需批准执行'));
      expect(key('plan-accept'), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugPrint('GOAL_UPLOAD separate=true immutable=true historyHidden=true');
    }, timeout: const Timeout(Duration(seconds: 65)));
  } else {
    test('resume original task $stage', () async {
      final saved = jsonDecode(record.readAsStringSync());
      final id = saved['id'] as String;
      final current = await goal();
      expect(current.remote!.id, id);
      expect(current.remote!.fingerprint, saved['proof']);
      expect(current.used, saved['used']);
      expect(current.suite, saved['suite']);
      expect((await history()).single.id, id);
      await denied(
        reviewGoalCargo(
          handle: handle,
          scope: scope,
          peer: device.peer,
          goalRevision: current.revision,
          delaySeconds: 0,
        ),
      );
      await action('review', revision: current.revision);
      var fresh = await goal();
      await denied(
        manage('accept', revision: fresh.revision),
        scheduled && stage == 'collect' && expected == 'passed'
            ? 'PROJECT_REVIEW_REQUIRED'
            : 'PROJECT_GOAL_REMOTE_REQUIRED',
      );
      if (stage == 'execute') {
        expect(current.remote!.state, 'ready');
        if (scheduled) {
          expect(fresh.schedule!.state, 'remote_approval');
          await denied(sync(fresh));
          await denied(tick(fresh));
        }
        final ready = await read(id);
        await drift(() => execute(ready));
        final queued = await execute(ready);
        expect(queued.state, 'queued');
        if (scheduled) {
          final detached = await goal();
          expect(detached.schedule!.state, 'detached');
          await denied(sync(detached));
          final armed = await configure(detached, 'enable');
          expect(armed.schedule!.next, 'sync');
          await denied(sync(armed, proof: 'invalid'));
          await denied(tick(armed));
          await drift(() => sync(armed));
          final observed = await sync(armed);
          expect(observed.remote!.id, id);
          expect(observed.remote!.state, 'queued');
          expect(observed.used, saved['used']);
          expect(observed.assessment, isNull);
          debugPrint(
            'SYNC_QUERY queued=true staleProofDenied=true driftDenied=true used=${observed.used}',
          );
        }
        await denied(execute(ready));
        expect((await history()).single.id, id);
        debugPrint(
          'GOAL_EXECUTE staleDenied=true duplicateDenied=true localCannotAccept=true',
        );
      } else {
        expect(stage, 'collect');
        if (scheduled && expected == 'revoked') {
          final armed = await configure(fresh, 'enable');
          final active = await sync(armed);
          expect(active.remote!.state, 'running');
          expect(active.assessment, isNull);
          fresh = active;
        }
        await drift(() => read(id));
        final result = await read(id);
        if (expected == 'revoked') {
          expect(result.state, 'running');
          expect(result.resultSha256, isNull);
          await revokeOwnedDevice(handle: handle, peer: device.peer);
          if (scheduled) {
            await denied(sync(fresh));
            debugPrint('SYNC_REVOKED running=true furtherQueryDenied=true');
          }
          await denied(read(id));
          final withdrawn = await goal();
          expect(withdrawn.remote!.device, isEmpty);
          expect(withdrawn.remote!.verdict, isNull);
          await denied(
            manage('accept', revision: withdrawn.revision),
            'PROJECT_GOAL_REMOTE_REQUIRED',
          );
          await restore(withdrawn.revision);
          debugPrint(
            'GOAL_COLLECT verdict=revoked bound=true purged=true revoked=true',
          );
          return;
        }
        expect(result.state, 'completed');
        expect(result.resultSha256, env['ORANGE_EXPECTED_REPORT']);
        if (sourceCase) {
          final headers = result.testLog!
              .split('\n')
              .where((s) => s.trimLeft().startsWith('Running '))
              .toList();
          expect(
            headers.length,
            (threeFiles
                    ? 9
                    : application
                    ? 7
                    : 3) +
                (withPlatformCase ? 1 : 0),
          );
          if (expected == 'mismatch') {
            expect(result.testLog, contains('test other_case ... ok'));
            expect(result.testLog, isNot(contains('test same_case ... ok')));
          }
          if (expected == 'test_failed') {
            expect(result.testLog, contains('test same_case ... FAILED'));
          }
          final identities = RegExp(
            r'^test .+ \.\.\. (?:ok|FAILED)$',
            multiLine: true,
          ).allMatches(result.testLog!);
          expect(identities.length, testCount);
          debugPrint('UTILITIES_TARGETS ${jsonEncode(headers)}');
          if (application) {
            for (final target in [
              'src/main.rs',
              'query/src/main.rs',
              'query/src/lib.rs',
              'query/tests/rules.rs',
              'tests/rules.rs',
              if (threeFiles) 'query/tests/whitespace.rs',
              if (threeFiles) 'utils/elapsed/tests/limits.rs',
            ]) {
              expect(
                headers.where((s) => s.contains('/project/$target (')),
                hasLength(1),
              );
            }
            expect(
              'test query_value ... ok'.allMatches(result.testLog!),
              hasLength(2),
            );
            expect(
              'test tests::boundary ... ok'.allMatches(result.testLog!),
              hasLength(2),
            );
          } else {
            expect(
              result.testLog,
              contains('test duration_must_not_wrap ... ok'),
            );
          }
          if (threeFiles) {
            expect(
              result.testLog,
              contains('test duration_must_not_wrap ... ok'),
            );
            expect(result.testLog, contains('test padded_value ... ok'));
          }
          expect(
            result.testLog,
            contains(
              'test tests::unicode_dotted_i_istanbul_highlighting ... ok',
            ),
          );
        }
        expect(
          result.testVerdict,
          expected == 'test_failed' ? 'test_failed' : 'passed',
        );
        fresh = await goal();
        final status = expected == 'passed'
            ? 'matched'
            : expected == 'mismatch'
            ? 'mismatch'
            : 'failed';
        if (fresh.remote!.verdict != status) {
          debugPrint(
            result.testLog
                ?.split('\n')
                .where((v) => v.contains('Running ') || v.startsWith('test '))
                .join('\n'),
          );
        }
        expect(fresh.remote!.verdict, status);
        expect(fresh.remote!.resultSha256, result.resultSha256);
        expect((await read(id)).resultSha256, result.resultSha256);
        if (scheduled) {
          await denied(sync(fresh));
          expect(fresh.used, saved['used']);
          if (expected == 'passed') {
            expect(fresh.assessment!.state, 'draft');
            expect(
              fresh.assessment!.steps.every((s) => s.output == null),
              isTrue,
            );
            fresh = (await manage(
              'role_approve',
              revision: fresh.revision,
              checked: fresh.assessment!.confirmation,
            ))!;
            for (var i = 0; i < 3; i++) {
              fresh = await advanceProjectReview(
                handle: handle,
                scope: scope,
                session: desk.id,
                revision: fresh.revision,
                confirmation: fresh.assessment!.confirmation,
              );
            }
            expect(fresh.assessment!.state, 'review');
            expect(fresh.used, saved['used'] + 3);
            expect(fresh.assessment!.steps.last.inputs, hasLength(2));
            fresh = (await manage(
              'role_ack',
              revision: fresh.revision,
              checked: fresh.assessment!.confirmation,
            ))!;
            debugPrint(
              'SYNC_REVIEW gated=true roles=3 merged=2 sameEvidence=true',
            );
          } else {
            expect(fresh.assessment, isNull);
            await denied(tick(fresh));
            debugPrint('SYNC_BLOCKED noRoles=true noReplay=true');
          }
        }
        if (expected == 'passed') {
          fresh = (await manage('accept', revision: fresh.revision))!;
          expect(fresh.stage, 'accepted');
        } else {
          await denied(
            manage('accept', revision: fresh.revision),
            'PROJECT_GOAL_REMOTE_REQUIRED',
          );
        }
        await deleteVirtualProject(handle: handle, id: id, peer: device.peer);
        expect(await history(), isEmpty);
        expect((await goal()).remote!.verdict, isNull);
        await denied(read(id));
        await revokeOwnedDevice(handle: handle, peer: device.peer);
        expect((await goal()).remote!.device, isEmpty);
        await restore(fresh.revision);
        debugPrint(
          'GOAL_COLLECT verdict=$status bound=true purged=true revoked=true',
        );
      }
    }, timeout: const Timeout(Duration(seconds: 65)));
  }
}

List<int> fileBytes(String path) => File(path).readAsBytesSync();
