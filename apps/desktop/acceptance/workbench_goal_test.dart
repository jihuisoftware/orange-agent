import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/text_goal_panel.dart';
import 'package:orange_desktop/text_goal_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String handle;
  late GoalJournal journal;
  late Directory root;
  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('oa-workbench-goal-');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_GOAL_BRIDGE']!,
      ),
    );
    handle = (await host.initializeHost(
      applicationDataDirectory: '${root.path}/client',
    )).handle;
    journal = GoalJournal(handle);
  });
  tearDownAll(() async {
    await host.closeHost(handle: handle);
    RustLib.dispose();
    await root.delete(recursive: true);
  });

  testWidgets(
    'open the exact saved revision without losing drafts or executing a step',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1370, 960);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final cache = TextGoalSession(handle);
      addTearDown(cache.dispose);
      final gateway = ChatGateway(handle);
      final chosen = (await t.runAsync(() async {
        final g = await journal.create('同名项目周报', '汇总');
        final a = await journal.edit(g, '核对订单\n汇总数据');
        await journal.create('同名项目周报', '其他');
        return a;
      }))!;
      Finder key(String k) => find.byKey(ValueKey(k));
      String value(String k) => t.widget<TextField>(key(k)).controller!.text;
      Future<void> wait(Finder finder) async {
        final timer = Stopwatch()..start();
        while (finder.evaluate().isEmpty) {
          if (timer.elapsed > const Duration(seconds: 8)) {
            fail('Missing $finder');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        // Yield wall-clock time for the real host actor. Determinate step
        // bars are content; only the unbounded loaders block a tap.
        final timer = Stopwatch()..start();
        while (t
            .widgetList<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .any((w) => w.value == null)) {
          if (timer.elapsed > const Duration(seconds: 12)) {
            fail('Host still loading for $f');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 30)),
          );
          await t.pump(const Duration(milliseconds: 40));
        }
        if (f.hitTestable().evaluate().isEmpty) {
          await t.ensureVisible(f);
        }
        await t.pump(const Duration(milliseconds: 300));
        await t.tap(f);
        await t.pump();
      }

      Future<void> studio() async {
        if (key('side-studio').hitTestable().evaluate().isEmpty) {
          await t.drag(find.byType(ListView).first, const Offset(0, 800));
          await t.pump(const Duration(milliseconds: 500));
        }
        await tap(key('side-studio'));
      }

      Future<void> list() async {
        await tap(key('studio-activity'));
        await tap(find.text('查看本机目标进度'));
        await wait(key('activity-goal-${chosen.id}'));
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
                          height: 760,
                          child: StudioPanel(
                            gateway: gateway,
                            goalSession: cache,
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
                          journal: journal,
                          session: cache,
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
      await t.enterText(key('goal-objective'), '未保存的邀请函');
      await t.enterText(key('goal-criterion'), '欢迎');
      await studio();
      await list();
      final pick = key('activity-goal-${chosen.id}');
      await tap(pick);
      await wait(key('goal-proposal'));
      expect(value('goal-proposal'), chosen.proposal);
      expect(find.text('必须包含「汇总」'), findsOneWidget);
      await t.enterText(key('goal-proposal'), '临时改动');
      await tap(key('goal-back-studio'));
      await list();
      expect(find.text('有未保存的修改'), findsOneWidget);
      await tap(pick);
      await wait(key('goal-proposal'));
      expect(value('goal-proposal'), '临时改动');
      // FRB DTO equality compares the two lists by reference. Check their contents.
      final unchanged = (await t.runAsync(() => journal.load(chosen.id)))!;
      expect(unchanged.id, chosen.id);
      expect(unchanged.revision, chosen.revision);
      expect(unchanged.objective, chosen.objective);
      expect(unchanged.criterion, chosen.criterion);
      expect(unchanged.proposal, chosen.proposal);
      expect(unchanged.steps, orderedEquals(chosen.steps));
      expect(unchanged.outputs, orderedEquals(chosen.outputs));
      expect(unchanged.modelId, chosen.modelId);
      expect(unchanged.pending, chosen.pending);
      expect(unchanged.accepted, chosen.accepted);
      await tap(find.text('返回新建页'));
      expect(value('goal-objective'), '未保存的邀请函');
      expect(value('goal-criterion'), '欢迎');
      await studio();
      await list();
      final changed = (await t.runAsync(() => journal.edit(chosen, '新版内容')))!;
      await tap(pick);
      await wait(find.textContaining('目标已经变更或被删除'));
      expect(key('goal-proposal'), findsNothing);
      expect(value('goal-objective'), '未保存的邀请函');
      await studio();
      await list();
      expect(find.text('有未保存的修改'), findsNothing);
      await t.runAsync(() async {
        final row = (await journal.list()).singleWhere(
          (r) => r.id == chosen.id,
        );
        expect(row.revision, changed.revision);
        await journal.delete(row);
      });
      await tap(pick);
      await wait(find.textContaining('目标已经变更或被删除'));
      expect(key('goal-proposal'), findsNothing);
      expect(value('goal-objective'), '未保存的邀请函');
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await t.pump();
      expect(value('goal-objective'), isEmpty);
      expect(cache.draft, isNull);
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'WORKBENCH_GOAL exact=true draft=true edit=true staleDenied=true deletedDenied=true noExecution=true backgroundCleared=true',
      );
    },
  );
}
