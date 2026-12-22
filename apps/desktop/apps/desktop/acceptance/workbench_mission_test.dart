import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/mission_driver.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/text_goal_panel.dart';
import 'package:orange_desktop/text_goal_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String handle;
  setUpAll(() async {
    final root = Platform.environment['ORANGE_COLLABORATION_ROOT']!;
    expect(
      root,
      matches(RegExp(r'^/private/tmp/oa-mission-hub-[a-zA-Z0-9_-]+$')),
    );
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_COLLABORATION_BRIDGE']!,
      ),
    );
    handle = (await host.initializeHost(
      applicationDataDirectory: '$root/client',
    )).handle;
    await host.connectLocalModel(
      handle: handle,
      selectedDirectory: '$root/client/service',
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: handle);
    RustLib.dispose();
  });
  testWidgets(
    'browsing is passive, stale handoff is rejected, only explicit resume dispatches',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1380, 1060);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final session = TextGoalSession(handle);
      final driver = MissionDriver(handle)..start();
      addTearDown(session.dispose);
      addTearDown(driver.dispose);
      final gateway = ChatGateway(handle);
      AgentAssignment task(String role, List<String> inputs) => AgentAssignment(
        slot: role,
        role: role,
        inputs: inputs,
        instruction: 'Return the single word Orange.',
        requiredText: 'Orange',
        forbiddenText: '',
        limit: 128,
        repairOnce: false,
      );
      // Simulate an already-approved revision saved after the foreground
      // scheduler's empty scan. Reading it must never schedule a model call.
      late Mission original;
      final chosen = (await t.runAsync(() async {
        await driver.refresh();
        final draft = await createMission(
          handle: handle,
          plan: MissionPlan(
            objective: 'Private workbench task',
            budget: 256,
            automatic: true,
            delaySeconds: 0,
            windowSeconds: 3600,
            assignments: [
              task('writer', []),
              task('editor', ['writer']),
            ],
          ),
        );
        final m = await approveMission(
          handle: handle,
          id: draft.id,
          revision: draft.revision,
          approval: draft.approval,
        );
        original = await createMission(handle: handle, plan: m.plan);
        return m;
      }))!;
      Finder key(String name) => find.byKey(ValueKey(name));
      final row = key('activity-mission-${chosen.id}');
      final details = key('mission-detail-${chosen.id}');
      Future<void> wait(bool Function() ready, String hint) async {
        final timer = Stopwatch()..start();
        while (!ready()) {
          if (timer.elapsed > const Duration(seconds: 25)) {
            fail('Timed out: $hint');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 45));
        }
      }

      Future<void> tap(Finder target) async {
        await wait(
          () =>
              target.evaluate().isNotEmpty &&
              !t
                  .widgetList<LinearProgressIndicator>(
                    find.byType(LinearProgressIndicator),
                  )
                  .any((w) => w.value == null),
          'button $target',
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
        if (target.hitTestable().evaluate().isEmpty) {
          await t.ensureVisible(target);
          await t.pump();
        }
        await t.tap(target.hitTestable());
        await t.pump();
      }

      Future<void> list() async {
        await tap(key('studio-activity'));
        await tap(find.text('查看协作进度'));
        await wait(() => row.evaluate().isNotEmpty, 'selected summary');
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PersonalNavigation(
              showModels: true,
              workbench: true,
              startInStudio: true,
              child: SingleChildScrollView(
                child: Column(
                  children: [
                    WorkbenchPage(
                      PersonalSection.studio,
                      child: SectionTarget(
                        PersonalSection.studio,
                        child: SizedBox(
                          height: 880,
                          child: StudioPanel(
                            gateway: gateway,
                            goalSession: session,
                            missions: driver,
                            modelReady: false,
                            workspaces: const [],
                          ),
                        ),
                      ),
                    ),
                    WorkbenchPage(
                      PersonalSection.goal,
                      child: SectionTarget(
                        PersonalSection.goal,
                        child: TextGoalPanel(
                          gateway: gateway,
                          journal: GoalJournal(handle),
                          session: session,
                          missions: driver,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tap(key('session-tools'));
      await tap(key('navigate-goal'));
      await t.enterText(key('goal-objective'), '未提交的个人草稿');
      await tap(key('side-studio'));
      await list();
      expect(find.text('Private workbench task'), findsNWidgets(2));
      expect(find.textContaining('Return the single word'), findsNothing);
      final summary = driver.rows.singleWhere((r) => r.id == chosen.id);
      expect(summary.ready, 1);
      expect(summary.waiting, 1);
      expect(summary.spent, 0);
      expect(summary.nextRole, 'writer');
      await t.pump(const Duration(seconds: 2));
      await tap(row);
      await wait(() => details.evaluate().isNotEmpty, 'revision checked');
      await t.pump(const Duration(seconds: 2));
      expect(driver.running, isNull);
      final untouched = (await t.runAsync(
        () => loadMission(handle: handle, id: chosen.id),
      ))!;
      expect(untouched.revision, chosen.revision);
      expect(untouched.spent, 0);
      expect(untouched.progress.every((step) => step.attempts == 0), isTrue);
      debugPrint('MISSION_OPEN exact=true attempts=0 spent=0');
      await tap(key('mission-back-studio'));
      await list();
      final paused = (await t.runAsync(
        () => controlMission(
          handle: handle,
          id: chosen.id,
          revision: chosen.revision,
          action: 'pause',
        ),
      ))!;
      await tap(row);
      await wait(
        () => find.textContaining('记录已改变').evaluate().isNotEmpty,
        'stale revision denied',
      );
      expect(details, findsNothing);
      expect(find.textContaining('Return the single word'), findsNothing);
      await tap(key('mission-row-${chosen.id}'));
      await wait(() => details.evaluate().isNotEmpty, 'reopen paused');
      expect(paused.spent, 0);
      expect(find.text('继续目标'), findsOneWidget);
      var requested = false;
      driver.addListener(() {
        if (!requested && driver.running == chosen.id) {
          requested = true;
          driver.pauseAfterStep(chosen.id);
        }
      });
      await tap(find.text('继续目标'));
      await wait(
        () =>
            requested &&
            !driver.busy &&
            driver.rows.any(
              (r) =>
                  r.id == chosen.id && r.completed == 1 && r.state == 'paused',
            ),
        'pause after first model result',
      );
      final result = (await t.runAsync(
        () => loadMission(handle: handle, id: chosen.id),
      ))!;
      expect(result.progress.first.output, contains('Orange'));
      expect(result.progress.last.attempts, 0);
      expect(result.spent, inInclusiveRange(1, 128));
      expect(result.plan.budget, 256);
      await tap(key('mission-back-studio'));
      await list();
      expect(find.textContaining('已暂停，需要手动继续'), findsOneWidget);
      expect(find.textContaining('下一步 · 定稿'), findsOneWidget);
      expect(find.textContaining('未提交的个人草稿'), findsNothing);
      await tap(key('activity-mission-${original.id}'));
      await tap(key('mission-edit-existing'));
      expect(t.widget<SwitchListTile>(key('mission-auto')).value, isTrue);
      await t.enterText(key('mission-objective'), 'Edited workbench task');
      await tap(key('mission-auto'));
      expect(t.widget<SwitchListTile>(key('mission-auto')).value, isFalse);
      await tap(find.text('保存修改并重新核对'));
      await wait(
        () => key('mission-draft-changes').evaluate().isNotEmpty,
        'draft changes',
      );
      expect(find.textContaining('改为手动逐步执行'), findsOneWidget);
      expect(find.text('修改已保存，尚未批准'), findsOneWidget);
      final fresh = (await t.runAsync(
        () => loadMission(handle: handle, id: original.id),
      ))!;
      expect(fresh.state, 'draft');
      expect(fresh.plan.objective, 'Edited workbench task');
      expect(fresh.id, original.id);
      expect(fresh.modelId, original.modelId);
      expect(fresh.revision, isNot(original.revision));
      expect(fresh.approvalRevision, fresh.revision);
      expect(fresh.approval, isNot(original.approval));
      expect(fresh.spent, 0);
      expect(fresh.plan.assignments.first.slot, 'writer');
      expect(fresh.plan.assignments.last.inputs, ['writer']);
      await tap(find.text('批准计划，手动逐步执行'));
      await wait(
        () => find.text('执行下一步').evaluate().isNotEmpty,
        'approved manual',
      );
      expect(key('mission-edit-existing'), findsNothing);
      final approved = (await t.runAsync(
        () => loadMission(handle: handle, id: original.id),
      ))!;
      expect(approved.state, 'active');
      expect(approved.plan.automatic, isFalse);
      expect(approved.spent, 0);
      expect(approved.progress.every((step) => step.attempts == 0), isTrue);
      expect(
        (await t.runAsync(() => listMissions(handle: handle)))!,
        hasLength(2),
      );
      debugPrint(
        'MISSION_EDIT idPreserved=true timingRestored=true proofRotated=true approved=true stepsRun=0',
      );
      await tap(key('mission-back-studio'));
      await tap(key('session-tools'));
      await tap(key('navigate-goal'));
      expect(
        t.widget<TextField>(key('goal-objective')).controller!.text,
        '未提交的个人草稿',
      );
      debugPrint(
        'MISSION_CONTROL staleDenied=true paused=true steps=1/2 draft=true budget=256',
      );
      await t.pumpWidget(const SizedBox());
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
