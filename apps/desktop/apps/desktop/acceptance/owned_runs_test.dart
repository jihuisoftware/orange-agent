// Separate desktop processes. Pairing is dedicated to this synthetic test.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/src/rust/api/goals.dart'
    show GoalOrigin, GoalRules, goalExecutionDevice;
import 'package:orange_desktop/src/rust/api/studio.dart' as studio;
import 'package:orange_desktop/text_goal_panel.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/agent_controller.dart';
import 'package:orange_desktop/agent_panel.dart';
import 'package:orange_desktop/studio_activity.dart';
import 'package:orange_desktop/studio_controller.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_RUN_ROOT']!;
  final stage = env['ORANGE_RUN_STAGE'];
  final planModel = env['ORANGE_RUN_MODEL'];
  final capacity = stage == 'capacity' || stage == 'capacity-resume';
  final transfer = stage == 'transfer';
  final checked = env['ORANGE_RUN_DELIVERY'] == '1';
  final create = transfer || stage == 'create' || stage == 'capacity';
  final state = File('$root/expect.json');
  late String handle;
  late OwnedDevice device;
  late String marker;
  late String endpoint;
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-run-ui-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_RUN_BRIDGE']!),
    );
    handle = (await host.initializeHost(
      applicationDataDirectory: '$root/client',
    )).handle;
    endpoint = env['ORANGE_RUN_ENDPOINT']!;
    if (create) {
      marker = (10000 + Random.secure().nextInt(90000)).toString();
      final offer = File('$root/pair.json').readAsStringSync();
      final r = await reviewOwnedModelPair(handle: handle, offerJson: offer);
      expect(r.device, env['ORANGE_RUN_DEVICE']);
      expect(r.endpoint, endpoint);
      expect(r.backend, env['ORANGE_RUN_BACKEND']);
      await confirmOwnedAction(
        handle: handle,
        reviewId: r.reviewId,
        digest: r.digest,
      );
    } else if (!capacity) {
      marker = jsonDecode(state.readAsStringSync())['marker'];
    }
    device = (await listOwnedDevices(handle: handle)).single;
    expect(device.device, env['ORANGE_RUN_DEVICE']);
    expect(device.endpoint, endpoint);
    if (transfer && planModel != null) expect(device.modelSha256, planModel);
  });
  tearDownAll(() async {
    await host.closeHost(handle: handle);
    RustLib.dispose();
  });

  Future<OwnedRunReview> preview() => reviewOwnedRunV2(
    handle: handle,
    peer: device.peer,
    startDelay: 300,
    windowSeconds: 600,
    steps: [
      const OwnedRunStep(
        text: 'synthetic task',
        previous: false,
        requiredText: '',
        maxTokens: 128,
        delaySeconds: 0,
      ),
    ],
  );
  Future<List<OwnedRun>> history() =>
      listOwnedRuns(handle: handle, peer: device.peer);
  if (stage == 'linked-reopen') {
    test('a fresh client queries the original receipt and blocks result reads after source deletion', () async {
      final expected = jsonDecode(state.readAsStringSync()) as Map;
      final j = GoalJournal(handle);
      final stored = await j.load(expected['goal'] as String);
      final linked = stored.execution!;
      expect(linked.runId, expected['run']);
      expect(linked.peer, device.peer);
      expect(linked.modelSha256, planModel);
      expect(linked.fingerprint, expected['fingerprint']);
      expect(linked.completed, 2);
      expect(linked.state, 'completed');
      if (checked) {
        expect(linked.validation, 'passed');
        expect(stored.delivery!.rules.repairOnce, isFalse);
        expect(stored.delivery!.original, isNull);
      }
      expect((await history()).single.id, linked.runId);
      final answer = await syncOwnedRun(
        handle: handle,
        peer: linked.peer,
        id: linked.runId,
      );
      expect(answer.result, contains('Orange'));
      if (checked) {
        expect(answer.validation, 'passed');
        expect(jsonDecode(answer.result!), {'product': 'Orange', 'units': 3});
        debugPrint('DELIVERY json=passed fields=2 extra_calls=0');
      }
      final source = stored.origin!;
      await studio.changeStudioSession(
        handle: handle,
        id: source.sessionId,
        revision: source.sessionRevision,
        action: 'delete',
        value: '',
      );
      await expectLater(j.load(stored.id), throwsA(isA<host.BridgeError>()));
      await expectLater(
        syncOwnedRun(handle: handle, peer: linked.peer, id: linked.runId),
        throwsA(
          isA<host.BridgeError>().having(
            (e) => e.code,
            'source deletion',
            'GOAL_CHANGED',
          ),
        ),
      );
      await forgetOwnedRun(handle: handle, peer: linked.peer, id: linked.runId);
      await revokeOwnedDevice(handle: handle, peer: device.peer);
      debugPrint(
        'DEVICE_LINK recovered=1 steps=2 reissued=0 source_deleted=denied revoked=true',
      );
    });
    return;
  }
  if (stage == 'unreachable') {
    test('offline inspection preserves the original queued plan', () async {
      final expected = jsonDecode(state.readAsStringSync());
      final row = (await history()).single;
      expect(row.id, expected['id']);
      expect(row.fingerprint, expected['fp']);
      expect(row.modelSha256, planModel);
      expect(row.state, 'queued');
      expect(row.waiting?.controlRevision, 2);
      expect(row.localName, '设备日报');
      expect(row.result, isNull);
      for (final query in [inspectOwnedRunProgress, syncOwnedRun]) {
        await expectLater(
          query(handle: handle, peer: device.peer, id: row.id),
          throwsA(
            isA<host.BridgeError>().having(
              (e) => e.code,
              'code',
              'OWNED_UNCONFIRMED',
            ),
          ),
        );
        expect((await history()).single, row);
      }
      expect((await listOwnedDevices(handle: handle)).single, device);
      debugPrint(
        'OFFLINE_PROGRESS unconfirmed=true original=true replay=false resultHidden=true',
      );
    });
    return;
  }
  if (transfer) {
    testWidgets(
      'a chat goal keeps its original device execution after submission',
      (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = const Size(950, 1500);
        addTearDown(t.view.resetPhysicalSize);
        addTearDown(t.view.resetDevicePixelRatio);
        final j = GoalJournal(handle);
        final source = await t.runAsync(() async {
          final text = checked
              ? 'Write a JSON sales record for product Orange with units 3. No code fences or commentary.'
              : 'Write the word Orange.';
          final session = await studio.checkpointStudioEditor(
            handle: handle,
            projectId: 'personal',
            draft: text,
            preferences: const studio.StudioPreferences(
              localProfile: 'current',
              protocol: 'chat_completions',
              outputLimit: 256,
              recentDevice: false,
            ),
          );
          final project = (await studio.studioProjects(handle: handle)).single;
          final blank = await j.create(
            text,
            'Orange',
            origin: GoalOrigin(
              projectId: project.id,
              projectRevision: project.revision,
              sessionId: session.head.id,
              sessionRevision: session.head.revision,
            ),
          );
          final old = await j.edit(blank, 'Return Orange.');
          final draft = await draftOwnedGoal(
            handle: handle,
            id: old.id,
            revision: old.revision,
          );
          final review = await reviewOwnedRunV2(
            handle: handle,
            peer: device.peer,
            steps: draft,
            startDelay: 0,
            windowSeconds: 600,
            goal: OwnedGoalLink(id: old.id, revision: old.revision),
          );
          final next = await j.edit(
            old,
            checked
                ? '1. Identify the product and quantity.\n2. Return exactly {"product":"Orange","units":3} without any surrounding text.'
                : '1. Write only Orange.\n2. Repeat Orange.',
          );
          await expectLater(
            submitOwnedRun(
              handle: handle,
              id: review.id,
              approvals: review.approvals,
            ),
            throwsA(
              isA<host.BridgeError>().having(
                (e) => e.code,
                'code',
                'GOAL_CHANGED',
              ),
            ),
          );
          expect(await history(), isEmpty);
          if (checked) {
            final finalDraft = await j.configure(
              next,
              const GoalRules(
                format: 'json',
                fields: ['product', 'units'],
                forbidden: 'TBD',
                minimumChars: 12,
                repairOnce: false,
              ),
            );
            final steps = await draftOwnedGoal(
              handle: handle,
              id: finalDraft.id,
              revision: finalDraft.revision,
            );
            expect(steps.first.text, isNot(contains('TBD')));
            expect(steps.last.text, contains('TBD'));
            return finalDraft;
          }
          return next;
        });
        expect(source, isNotNull);
        final task = GlobalKey<AgentPanelState>();
        final controller = AgentController(
          NativeAgentCommands(handle),
          serviceDirectory: () async => 'managed',
        );
        addTearDown(controller.dispose);
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Stack(
                children: [
                  Offstage(
                    child: AgentPanel(
                      key: task,
                      controller: controller,
                      workspaces: const [],
                    ),
                  ),
                  TextGoalPanel(
                    gateway: ChatGateway(handle),
                    journal: j,
                    toWorkspaceDraft: (text) =>
                        task.currentState!.stageReviewedText(text),
                  ),
                ],
              ),
            ),
          ),
        );
        Future<void> settleNative() async {
          // A Flutter-only pump can advance the fake clock for minutes
          // before a real SQLite or IPC response gets one event-loop turn.
          for (var i = 0; i < 200; i++) {
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await t.pump(const Duration(milliseconds: 40));
            if (!t
                .widgetList<LinearProgressIndicator>(
                  find.byType(LinearProgressIndicator),
                )
                .any((p) => p.value == null)) {
              return;
            }
          }
          fail('Timed out waiting for native task metadata');
        }

        Future<void> tap(Finder f) async {
          for (var i = 0; i < 150 && f.evaluate().isEmpty; i++) {
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await t.pump(const Duration(milliseconds: 40));
          }
          expect(f, findsOneWidget);
          await t.ensureVisible(f);
          await settleNative();
          await t.pump(const Duration(milliseconds: 400));
          await t.tap(f.hitTestable());
          await t.pump();
        }

        await tap(find.text('查看已保存目标'));
        await tap(find.byKey(ValueKey('saved-${source!.id}')));
        await tap(find.text('交给自有设备执行'));
        await tap(find.byKey(ValueKey('goal-peer-${device.peer}')));
        await tap(find.text('预览计划'));
        Future<void> approve(int step) async {
          final finder = find.byKey(ValueKey('run-approve-$step'));
          for (
            var i = 0;
            i < 150 &&
                find.byKey(const ValueKey('run-submit')).evaluate().isEmpty;
            i++
          ) {
            await t.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 25)),
            );
            await t.pump(const Duration(milliseconds: 40));
          }
          final view = find.byKey(const ValueKey('device-plan-body'));
          if (finder.evaluate().isEmpty) {
            await t.scrollUntilVisible(
              finder,
              240,
              scrollable: find
                  .descendant(of: view, matching: find.byType(Scrollable))
                  .first,
              maxScrolls: 8,
            );
          }
          await tap(finder);
        }

        await approve(0);
        final submit = find.byKey(const ValueKey('run-submit'));
        expect(t.widget<FilledButton>(submit).onPressed, isNull);
        expect(await t.runAsync(history), isEmpty);
        await approve(1);
        await tap(submit);
        for (
          var i = 0;
          i < 200 &&
              (find.textContaining('节点已接收').evaluate().isEmpty ||
                  find.byType(LinearProgressIndicator).evaluate().isNotEmpty);
          i++
        ) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 30));
        }
        expect(find.textContaining('节点已接收'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        final answer = await t.runAsync(() async {
          final row = (await history()).single;
          await expectLater(
            j.selected(source.id, source.revision),
            throwsA(isA<host.BridgeError>()),
          );
          final reserved = await j.load(source.id);
          expect(reserved.execution!.runId, row.id);
          expect(reserved.execution!.fingerprint, row.fingerprint);
          expect(reserved.execution!.tokenLimit, 256);
          expect(
            await goalExecutionDevice(
              handle: handle,
              id: source.id,
              revision: reserved.revision,
            ),
            device,
          );
          await expectLater(
            draftOwnedGoal(
              handle: handle,
              id: source.id,
              revision: reserved.revision,
            ),
            throwsA(isA<host.BridgeError>()),
          );
          await expectLater(
            j.edit(reserved, 'repeat'),
            throwsA(isA<host.BridgeError>()),
          );
          for (var i = 0; i < 150; i++) {
            final status = await syncOwnedRun(
              handle: handle,
              peer: device.peer,
              id: row.id,
            );
            if (status.state == 'completed') {
              expect(status.completed, 2);
              expect(status.result, contains('Orange'));
              final original = await j.selected(source.id, reserved.revision);
              expect(original.origin, source.origin);
              expect(original.execution!.completed, 2);
              expect(original.execution!.state, 'completed');
              if (checked) {
                expect(status.validation, 'passed');
                expect(original.execution!.validation, 'passed');
                expect(jsonDecode(status.result!), {
                  'product': 'Orange',
                  'units': 3,
                });
              }
              final recovered = await studio.studioTaskRecovery(
                handle: handle,
                projectId: source.origin!.projectId,
                revision: source.origin!.projectRevision,
              );
              expect(recovered.goals.single.execution, original.execution);
              expect(original.proposal, source.proposal);
              expect(original.steps, isEmpty);
              expect(original.outputs, isEmpty);
              return status;
            }
            expect(status.state, anyOf('queued', 'running', 'waiting'));
            await Future<void>.delayed(const Duration(milliseconds: 500));
          }
          fail('Device did not finish the linked goal');
        });
        expect(answer, isNotNull);
        expect(task.currentState!.prompt.text, isEmpty);
        await tap(find.text('同步结果'));
        await tap(find.byKey(const ValueKey('run-to-draft')));
        for (
          var i = 0;
          i < 100 && task.currentState!.prompt.text.isEmpty;
          i++
        ) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 30));
        }
        await settleNative();
        for (
          var i = 0;
          i < 100 &&
              find
                  .byKey(const ValueKey('goal-device-status'))
                  .evaluate()
                  .isEmpty;
          i++
        ) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 30));
        }
        expect(find.text('交给自有设备执行'), findsNothing);
        expect(
          find.byKey(const ValueKey('goal-device-status')),
          findsOneWidget,
        );
        await tap(find.byKey(const ValueKey('goal-device-status')));
        await tap(find.byTooltip('关闭计划任务'));
        await settleNative();
        expect(await t.runAsync(history), hasLength(1));
        final state = task.currentState!;
        expect(state.prompt.text, endsWith(jsonEncode(answer!.result)));
        expect(state.selected, isNull);
        expect(
          state.allowCreation ||
              state.allowEditing ||
              state.allowMemory ||
              state.writeMemory,
          isFalse,
        );
        expect(controller.runId, isNull);
        expect(state.stageReviewedText('replacement'), isFalse);
        await t.runAsync(() async {
          if (env['ORANGE_RUN_REOPEN'] == '1') {
            File('$root/expect.json').writeAsStringSync(
              jsonEncode({
                'marker': marker,
                'goal': source.id,
                'run': answer.id,
                'fingerprint': answer.fingerprint,
              }),
            );
            return;
          }
          await forgetOwnedRun(
            handle: handle,
            peer: device.peer,
            id: answer.id,
          );
          await revokeOwnedDevice(handle: handle, peer: device.peer);
        });
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        expect(state.prompt.text, isEmpty);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await t.pump();
        debugPrint(
          'DEVICE_DRAFT answerVerified=true permissionReset=true executed=false backgroundCleared=true',
        );
      },
    );
    return;
  }
  if (create) {
    test(
      'missing consent, stale and discarded tickets never create an intent',
      () async {
        final r = await preview();
        await expectLater(
          submitOwnedRun(handle: handle, id: r.id, approvals: []),
          throwsA(isA<host.BridgeError>()),
        );
        await expectLater(
          submitOwnedRun(handle: handle, id: r.id, approvals: r.approvals),
          throwsA(isA<host.BridgeError>()),
        );
        final next = await preview();
        await discardOwnedRun(handle: handle, id: next.id);
        await expectLater(
          submitOwnedRun(
            handle: handle,
            id: next.id,
            approvals: next.approvals,
          ),
          throwsA(isA<host.BridgeError>()),
        );
        expect(await history(), isEmpty);
      },
    );
  }
  if (stage == 'capacity') {
    test('fill this peer’s four pending slots', () async {
      for (var i = 0; i < 4; i++) {
        final r = await preview();
        final row = await submitOwnedRun(
          handle: handle,
          id: r.id,
          approvals: r.approvals,
        );
        expect(row.state, 'queued');
      }
      expect(await history(), hasLength(4));
    });
  }
  testWidgets(
    capacity
        ? 'full queue resolves the fifth submission across restart'
        : create
        ? 'approve two steps, submit exactly once and exit'
        : 'restart without a prompt, retrieve by original id and erase',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(820, 800);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<void> wait(bool Function() f) async {
        final limit = DateTime.now().add(const Duration(seconds: 20));
        while (!f()) {
          if (DateTime.now().isAfter(limit)) fail('Missing scheduled task UI');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> idle() async {
        await wait(
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await t.pumpAndSettle();
      }

      Future<void> tap(Finder f) async {
        await wait(() => f.evaluate().isNotEmpty);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
        await idle();
      }

      Finder key(String k) => find.byKey(ValueKey('run-$k'));
      if (!create && !capacity) {
        final studio = StudioController(ChatGateway(handle));
        addTearDown(studio.dispose);
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 238,
                child: StudioActivity(
                  studio: studio,
                  agent: null,
                  ready: false,
                  close: () {},
                ),
              ),
            ),
          ),
        );
        await idle();
        final expected = jsonDecode(state.readAsStringSync());
        final id = expected['id'] as String;
        expect(find.byKey(ValueKey('plan-$id')), findsOneWidget);
        expect(find.textContaining(marker), findsNothing);
        expect(find.text('设备日报'), findsOneWidget);
        await tap(find.byKey(const ValueKey('device-plans-all')));
        await tap(find.byKey(const ValueKey('plan-filter-active')));
        await t.enterText(find.byKey(const ValueKey('plan-search')), '日报');
        await t.pump(const Duration(milliseconds: 250));
        await idle();
        await tap(find.byKey(ValueKey('plan-$id')));
        expect(find.text('设备计划详情'), findsOneWidget);
        expect(find.text('设备日报'), findsOneWidget);
        expect(find.text('新建计划'), findsNothing);
        expect(find.text(id), findsOneWidget);
        debugPrint('PLAN_CENTER local=true active=true search=true exact=true');
      } else {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: OwnedNodePanel(handle: handle),
              ),
            ),
          ),
        );
        await tap(find.text('自有设备推理'));
        await tap(find.text(endpoint));
        await tap(find.text('设备计划任务'));
      }
      if (capacity) {
        if (create) {
          await tap(find.text('新建计划'));
          await t.enterText(key('prompt-0'), 'This must never be scheduled.');
          await tap(find.text('预览计划'));
          await tap(key('approve-0'));
          await tap(key('submit'));
          expect(find.textContaining('队列是否已满'), findsOneWidget);
        }
        final rows = (await t.runAsync(history))!;
        expect(rows, hasLength(5));
        expect(rows.where((r) => r.state == 'queued'), hasLength(4));
        final denied = rows.singleWhere((r) => r.state == 'not_admitted');
        expect(denied.completed, 0);
        expect(denied.nextUnix, isNull);
        expect(denied.result, isNull);
        expect(find.textContaining('接收结果未确认'), findsNothing);
        await t.scrollUntilVisible(
          find.textContaining('设备未接收'),
          150,
          scrollable: find
              .descendant(
                of: find.byType(Dialog),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        expect(find.textContaining('重新批准'), findsOneWidget);
        return;
      }
      if (create) {
        await tap(find.text('新建计划'));
        if (planModel != null) {
          expect(device.modelSha256, isNot(planModel));
          await tap(key('models'));
          await tap(key('model-$planModel'));
          expect(
            t.widget<ChoiceChip>(key('model-$planModel')).selected,
            isTrue,
          );
        }
        await tap(find.text('批准后尽快').first);
        await tap(find.text('1 分钟后').last);
        await t.enterText(
          key('prompt-0'),
          'Repeat this exact five digit code and nothing else: $marker',
        );
        await t.enterText(key('required-0'), marker);
        await tap(find.text('添加一步'));
        await t.enterText(
          key('prompt-1'),
          'Repeat just the five digit code in the previous answer.',
        );
        // The model picker adds a row. Scroll the lazy list until both
        // the second step's controls and the final review action are built.
        await t.scrollUntilVisible(
          key('carry-1'),
          135,
          scrollable: find
              .descendant(
                of: find.byType(Dialog),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await t.pumpAndSettle();
        await tap(key('carry-1'));
        if (planModel != null) {
          await tap(find.text('不等待'));
          await tap(find.text('1 分钟').last);
        }
        await tap(find.text('预览计划'));
        if (planModel != null) {
          expect(find.textContaining(planModel), findsOneWidget);
        }
        expect(t.widget<FilledButton>(key('submit')).onPressed, isNull);
        await tap(key('approve-0'));
        expect(t.widget<FilledButton>(key('submit')).onPressed, isNull);
        expect(await t.runAsync(history), isEmpty);
        await tap(key('approve-1'));
        await tap(key('submit'));
        await wait(() => find.textContaining('节点已接收').evaluate().isNotEmpty);
        final r = (await t.runAsync(history))!.single;
        expect(r.result, isNull);
        expect(r.total, 2);
        expect(r.modelSha256, planModel ?? device.modelSha256);
        expect(r.state, 'queued');
        expect(r.waiting?.reason, 'scheduled');
        expect(find.textContaining('等待定时启动'), findsOneWidget);
        await tap(find.text('暂停计划'));
        await tap(find.text('确认暂停'));
        final held = (await t.runAsync(history))!.single;
        expect(held.waiting?.reason, 'held');
        expect(held.deadlineUnix, r.deadlineUnix);
        expect(held.id, r.id);
        await tap(find.text('恢复计划'));
        await tap(find.text('确认恢复'));
        final resumed = (await t.runAsync(history))!.single;
        expect(resumed.waiting?.reason, 'scheduled');
        expect(resumed.waiting?.controlRevision, 2);
        expect(resumed.deadlineUnix, r.deadlineUnix);
        expect(resumed.fingerprint, r.fingerprint);
        await tap(find.byTooltip('设置本机名称'));
        await t.enterText(find.byKey(ValueKey('name-${r.id}')), '设备日报');
        await tap(find.text('保存名称'));
        expect((await t.runAsync(history))!.single.localName, '设备日报');
        debugPrint('PLAN_NAME local=true fingerprintPreserved=true');
        debugPrint(
          'HOLD paused=true resumed=true original=true deadlinePreserved=true',
        );
        expect(r.completed, 0);
        expect(
          int.parse(r.nextUnix!),
          greaterThan(DateTime.now().millisecondsSinceEpoch ~/ 1000),
        );
        state.writeAsStringSync(
          jsonEncode({
            'id': r.id,
            'fp': r.fingerprint,
            'marker': marker,
            'start': int.parse(r.nextUnix!),
          }),
        );
        debugPrint('APPROVED_ALL queued=true autoReplay=false');
      } else {
        final expected = jsonDecode(state.readAsStringSync());
        final r = (await t.runAsync(history))!.single;
        expect(r.id, expected['id']);
        expect(r.modelSha256, planModel ?? device.modelSha256);
        expect(r.fingerprint, expected['fp']);
        expect(r.waiting?.controlRevision, 2);
        expect(r.result, isNull);
        expect(r.waiting?.reason, 'scheduled');
        expect(key('result'), findsNothing);
        await tap(find.text('跟踪进度'));
        await wait(() => find.textContaining('计划已完成。点击').evaluate().isNotEmpty);
        final status = (await t.runAsync(history))!.single;
        expect(status.id, r.id);
        expect(status.modelSha256, r.modelSha256);
        if (planModel != null) {
          expect(
            (await t.runAsync(() => listOwnedDevices(handle: handle)))!
                .single
                .modelSha256,
            device.modelSha256,
          );
          debugPrint(
            'PLAN_PROFILE pairingUnchanged=true pinnedAfterRestart=true',
          );
        }
        expect(status.state, 'completed');
        expect(status.waiting, isNull);
        expect(status.localName, '设备日报');
        expect(status.result, isNull);
        expect(key('result'), findsNothing);
        expect(find.textContaining(marker), findsNothing);
        debugPrint(
          'PROGRESS scheduled=true reopened=true noAnswer=true noReplay=true',
        );
        await tap(find.text('同步结果'));
        final until = DateTime.now().add(const Duration(seconds: 120));
        while (key('result').evaluate().isEmpty) {
          if (DateTime.now().isAfter(until)) fail('No confirmed answer');
          await t.runAsync(
            () => Future<void>.delayed(const Duration(seconds: 1)),
          );
          await tap(find.text('同步结果'));
        }
        expect(t.widget<SelectableText>(key('result')).data, contains(marker));
        expect(find.textContaining('2/2 步'), findsOneWidget);
        expect((await t.runAsync(history))!.single.result, isNull);
        await t.pump(const Duration(seconds: 121));
        await t.pumpAndSettle();
        expect(key('result'), findsNothing);
        await tap(find.text('同步结果'));
        expect(t.widget<SelectableText>(key('result')).data, contains(marker));
        await tap(find.text('删除设备回答'));
        await tap(find.text('确认删除设备回答'));
        expect(key('result'), findsNothing);
        final deleted = (await t.runAsync(history))!.single;
        expect(deleted.state, 'deleted');
        expect(deleted.localName, isNull);
        debugPrint('RESULT_SYNC original=true linked=true deleted=true');
      }
      await tap(find.byTooltip('关闭计划任务'));
      if (!create && !capacity) {
        await wait(() => find.text('没有符合条件的计划。').evaluate().isNotEmpty);
        await tap(find.byTooltip('关闭设备计划'));
        await wait(() => find.text('暂无计划记录').evaluate().isNotEmpty);
        debugPrint('PLAN_REMOVED list=true sidebar=true');
      }
      await t.pumpWidget(const SizedBox());
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
  if (stage == 'capacity-resume') {
    test('final refusal cannot be queried, replayed or cancelled', () async {
      final row = (await history()).singleWhere(
        (r) => r.state == 'not_admitted',
      );
      final changed = throwsA(
        isA<host.BridgeError>().having((e) => e.code, 'code', 'OWNED_CHANGED'),
      );
      await expectLater(
        syncOwnedRun(handle: handle, peer: device.peer, id: row.id),
        changed,
      );
      await expectLater(
        cancelOwnedRun(handle: handle, peer: device.peer, id: row.id),
        changed,
      );
      await expectLater(
        submitOwnedRun(handle: handle, id: row.id, approvals: []),
        changed,
      );
      await revokeOwnedDevice(handle: handle, peer: device.peer);
      expect(await listOwnedDevices(handle: handle), isEmpty);
    });
  } else if (!create) {
    test(
      'cancel a queued request and revoke credentials and local history',
      () async {
        final r = await preview();
        final row = await submitOwnedRun(
          handle: handle,
          id: r.id,
          approvals: r.approvals,
        );
        expect(row.state, 'queued');
        await expectLater(
          submitOwnedRun(handle: handle, id: r.id, approvals: r.approvals),
          throwsA(isA<host.BridgeError>()),
        );
        final cancelled = await cancelOwnedRun(
          handle: handle,
          peer: device.peer,
          id: row.id,
        );
        expect(cancelled.state, 'cancelled');
        await revokeOwnedDevice(handle: handle, peer: device.peer);
        expect(await listOwnedDevices(handle: handle), isEmpty);
        final local = await listDevicePlans(
          handle: handle,
          category: 'all',
          search: '',
          page: 0,
        );
        expect(local.devices, isEmpty);
        expect(local.runs, isEmpty);
        await expectLater(
          openDevicePlan(
            handle: handle,
            peer: device.peer,
            device: device.device,
            id: row.id,
            fingerprint: row.fingerprint,
          ),
          throwsA(isA<host.BridgeError>()),
        );
        await expectLater(history(), throwsA(isA<host.BridgeError>()));
        await expectLater(
          syncOwnedRun(handle: handle, peer: device.peer, id: row.id),
          throwsA(isA<host.BridgeError>()),
        );
      },
    );
  }
}
