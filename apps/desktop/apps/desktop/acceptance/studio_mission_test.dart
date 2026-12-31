// Isolated foreground studio, no model, paired peer or inference task required.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/mission_driver.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/collaboration.dart';
import 'package:orange_desktop/src/rust/api/goals.dart' show GoalOrigin;
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/text_goal_panel.dart';
import 'package:orange_desktop/text_goal_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory tmp;
  late String h;
  Future<void> open([String profile = 'private']) async {
    h = (await openPersonalProfile('${tmp.path}/$profile')).handle;
  }

  setUpAll(() async {
    tmp = await Directory('/private/tmp').createTemp('oa-missions-');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    await open();
  });
  tearDownAll(() async {
    await closeHost(handle: h);
    RustLib.dispose();
    await tmp.delete(recursive: true);
  });
  test('two independent readers and a single merge do not share dispatch authority', () async {
    final plan = await suggestMissionGraph(
      objective: '请多 Agent 核对报价',
      requiredText: '结论',
      codex: false,
    );
    expect(plan.assignments.map((a) => a.slot), ['proposal', 'audit', 'final']);
    expect(plan.assignments.take(2).every((a) => a.inputs.isEmpty), isTrue);
    expect(plan.assignments.last.inputs, ['proposal', 'audit']);
    expect(plan.parallel, isNot(true));
    expect(plan.automatic, isTrue);
    expect(plan.budget, 1024);
    expect(await listMissions(handle: h), isEmpty);
  });
  const text = '分别分析成本；核对交付风险；然后比较方案；最后给出建议';
  final denied = throwsA(isA<BridgeError>());
  testWidgets(
    'preview and save from chat without model, reopen the same plan and preserve the parent draft',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1440, 1120);
      final session = TextGoalSession(h);
      final driver = MissionDriver(h);
      final gateway = ChatGateway(h);
      final studio = GlobalKey<StudioPanelState>();
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> wait(Finder item, {bool editor = false}) async {
        final timer = Stopwatch()..start();
        while (item.evaluate().isEmpty ||
            (editor && studio.currentState?.c.busy != false)) {
          if (timer.elapsed > const Duration(seconds: 14)) {
            fail(
              'Waiting for $item. ${t.widgetList<Text>(find.byType(Text)).map((w) => w.data).toList().reversed.take(14)}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 35)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> tap(Finder item) async {
        await wait(item);
        if (item.hitTestable().evaluate().isEmpty) {
          await t.pump(const Duration(milliseconds: 350));
          await t.ensureVisible(item);
          await t.pump(const Duration(milliseconds: 370));
        }
        await t.tap(item.hitTestable());
        await t.pump();
      }

      try {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PersonalNavigation(
                workbench: true,
                showModels: true,
                startInStudio: true,
                child: SingleChildScrollView(
                  child: Column(
                    children: [
                      WorkbenchPage(
                        PersonalSection.studio,
                        child: SectionTarget(
                          PersonalSection.studio,
                          child: SizedBox(
                            height: 940,
                            child: StudioPanel(
                              key: studio,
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
                            journal: GoalJournal(h),
                            session: session,
                            missions: driver,
                            revealOrigin: (o) =>
                                studio.currentState!.revealOrigin(o),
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
        await wait(key('studio-input'), editor: true);
        await t.enterText(key('studio-input'), text);
        await t.pump();
        await tap(key('studio-add'));
        await tap(key('studio-preview-task'));
        await wait(key('mission-save-studio'));
        expect(find.text('本机最多 2 路并行'), findsOneWidget);
        expect(find.textContaining('读取第 1、2、3 步'), findsOneWidget);
        expect((await t.runAsync(() => listMissions(handle: h)))!, isEmpty);
        await tap(key('mission-save-studio'));
        await wait(key('mission-approve'));
        expect(
          t.widget<FilledButton>(key('mission-approve')).onPressed,
          isNull,
        );
        final draft = (await t.runAsync(() => listMissions(handle: h)))!.single;
        expect([draft.state, draft.spent, draft.ready], ['draft', 0, 1]);
        expect(draft.origin?.sessionId, studio.currentState!.c.room!.head.id);
        await tap(key('mission-browse-owned'));
        await wait(find.textContaining('没有已配对且默认使用 9B'));
        await tap(key('mission-back-studio'));
        await wait(key('studio-linked-mission'));
        expect(t.widget<TextField>(key('studio-input')).controller!.text, text);
        await tap(key('studio-add'));
        await tap(key('studio-preview-task'));
        await wait(key('task-to-mission'));
        expect(find.text('打开已关联协作'), findsOneWidget);
        await tap(key('task-to-mission'));
        await wait(key('mission-detail-${draft.id}'));
        expect(
          (await t.runAsync(() => listMissions(handle: h)))!.single.id,
          draft.id,
        );
        await tap(key('mission-back-studio'));
        await tap(key('studio-linked-mission'));
        await wait(key('mission-detail-${draft.id}'));
        expect(
          (await t.runAsync(() => loadMission(handle: h, id: draft.id)))!.spent,
          0,
        );
        debugPrint(
          'STUDIO_MISSION saved=1 preview=passive target=unassigned draft=preserved repeated=opened calls=0',
        );
      } finally {
        await t.pumpWidget(const SizedBox.shrink());
        driver.dispose();
        session.dispose();
        t.view.resetDevicePixelRatio();
        t.view.resetPhysicalSize();
      }
    },
  );
  test('fresh profile connection restores only visible origins, revision, archive, delete and revoke fence all reads', () async {
    await closeHost(handle: h);
    await open('scope');
    final saved = await checkpointStudioEditor(
      handle: h,
      projectId: 'personal',
      draft: text,
      preferences: const StudioPreferences(
        localProfile: 'current',
        protocol: 'chat_completions',
        outputLimit: 256,
        recentDevice: false,
      ),
    );
    final personal = (await studioProjects(handle: h)).single;
    final row = await saveStudioMission(
      handle: h,
      origin: GoalOrigin(
        projectId: personal.id,
        projectRevision: personal.revision,
        sessionId: saved.head.id,
        sessionRevision: saved.head.revision,
      ),
      plan: await suggestMissionGraph(
        objective: text,
        requiredText: '结论',
        codex: false,
      ),
    );
    await closeHost(handle: h);
    await open('scope');
    final reloaded = await loadMissionRevision(
      handle: h,
      id: row.id,
      revision: row.revision,
    );
    expect(reloaded.origin, row.origin);
    expect(reloaded.nextSlots, ['plan']);
    expect(reloaded.modelId, 'unassigned');
    await expectLater(
      approveMission(
        handle: h,
        id: row.id,
        revision: row.revision,
        approval: reloaded.approval,
      ),
      denied,
    );
    await expectLater(
      saveStudioMission(handle: h, origin: row.origin!, plan: reloaded.plan),
      denied,
    );
    Future<void> change(String action) async {
      final id = row.origin!.sessionId;
      final r = await openStudioSession(handle: h, id: id);
      await changeStudioSession(
        handle: h,
        id: id,
        revision: r.head.revision,
        action: action,
        value: '',
      );
    }

    await change('archive');
    expect(await listMissions(handle: h), isEmpty);
    await expectLater(loadMission(handle: h, id: row.id), denied);
    await expectLater(
      editMissionDraft(
        handle: h,
        id: row.id,
        revision: row.revision,
        plan: reloaded.plan,
      ),
      denied,
    );
    await change('restore');
    expect((await listMissions(handle: h)).single.id, row.id);
    await change('delete');
    await expectLater(loadMission(handle: h, id: row.id), denied);
    expect(await listMissions(handle: h), isEmpty);

    final dir = await Directory('${tmp.path}/project').create();
    final w = await authorizeWorkspace(
      handle: h,
      requestId: 'mission-workspace',
      selectedDirectory: dir.path,
    );
    final p = await createStudioProject(
      handle: h,
      title: 'Project',
      workspace: HostWorkspaceRef(
        workspaceId: w.workspaceId,
        permissionVersion: w.permissionVersion,
        sessionToken: w.sessionToken!,
      ),
    );
    Future<StudioProject> project(String id) async =>
        (await studioProjects(handle: h)).singleWhere((p) => p.id == id);
    Future<GoalOrigin> draft(String body, {SessionHead? before}) async {
      final current = await checkpointStudioEditor(
        handle: h,
        projectId: p,
        id: before?.id,
        revision: before?.revision,
        draft: body,
        preferences: const StudioPreferences(
          localProfile: 'current',
          protocol: 'chat_completions',
          outputLimit: 256,
          recentDevice: false,
        ),
      );
      return GoalOrigin(
        projectId: p,
        projectRevision: (await project(p)).revision,
        sessionId: current.head.id,
        sessionRevision: current.head.revision,
      );
    }

    final secret = await draft('[local-only] report');
    final plan = await suggestMissionGraph(
      objective: '[local-only] report',
      requiredText: 'ok',
      codex: false,
    );
    await expectLater(
      saveStudioMission(handle: h, origin: secret, plan: plan),
      denied,
    );
    final before = (await openStudioSession(
      handle: h,
      id: secret.sessionId,
    )).head;
    final src = await draft(text, before: before);
    await expectLater(
      saveStudioMission(handle: h, origin: secret, plan: reloaded.plan),
      denied,
    );
    await expectLater(
      saveStudioMission(handle: h, origin: src, plan: plan),
      denied,
    );
    final linked = await saveStudioMission(
      handle: h,
      origin: src,
      plan: reloaded.plan,
    );
    final other = await project('personal');
    expect(
      (await studioTaskRecovery(
        handle: h,
        projectId: other.id,
        revision: other.revision,
      )).missions,
      isEmpty,
    );
    expect(
      (await studioTaskRecovery(
        handle: h,
        projectId: p,
        revision: src.projectRevision,
      )).missions.single.id,
      linked.id,
    );
    await revokeWorkspace(
      handle: h,
      workspaceId: w.workspaceId,
      expectedVersion: w.permissionVersion,
    );
    expect(await listMissions(handle: h), isEmpty);
    await expectLater(loadMission(handle: h, id: linked.id), denied);
    await expectLater(
      controlMission(
        handle: h,
        id: linked.id,
        revision: linked.revision,
        action: 'resume',
      ),
      denied,
    );
    debugPrint(
      'MISSION_SCOPE restored=true duplicate=denied archived=hidden deleted=denied private=denied other_project=hidden revoked=denied',
    );
  });
}
