import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/assistant_desk.dart';
import 'package:orange_desktop/goal_journal.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/studio.dart' as studio;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_model_picker.dart';
import 'package:orange_desktop/studio_routing.dart';
import 'package:orange_desktop/task_preview.dart';
import 'package:orange_desktop/text_goal_panel.dart';
import 'package:orange_desktop/text_goal_session.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'preview, reject stale source, and stage exactly one editable text plan',
    (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1280, 960);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final temp = await t.runAsync(
        () => Directory.systemTemp.createTemp('oa-draft-'),
      );
      final handle = (await t.runAsync(() async {
        await RustLib.init(
          externalLibrary: ExternalLibrary.open(
            Platform.environment['ORANGE_GOAL_BRIDGE']!,
          ),
        );
        return (await host.initializeHost(
          applicationDataDirectory: '${temp!.path}/profile',
        )).handle;
      }))!;
      final session = TextGoalSession(handle);
      addTearDown(() async {
        session.dispose();
        await host.closeHost(handle: handle);
        RustLib.dispose();
        await temp!.delete(recursive: true);
      });
      final gateway = ChatGateway(handle), journal = GoalJournal(handle);
      final workbench = GlobalKey<StudioPanelState>();
      Finder key(String id) => find.byKey(ValueKey(id));
      Future<void> wait(bool Function() condition, String desc) async {
        final watch = Stopwatch()..start();
        while (!condition()) {
          if (watch.elapsed > const Duration(seconds: 8)) {
            fail('Timeout waiting for $desc');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 15)),
          );
          await t.pump(const Duration(milliseconds: 35));
        }
      }

      Future<void> tap(String id) async {
        await wait(() => key(id).hitTestable().evaluate().isNotEmpty, id);
        await t.tap(key(id));
        await t.pump();
        await t.pump(const Duration(milliseconds: 350));
      }

      String input(String id) => t.widget<TextField>(key(id)).controller!.text;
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
                            key: workbench,
                            gateway: gateway,
                            modelReady: false,
                            workspaces: const [],
                            goalSession: session,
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
                          revealOrigin: (origin) =>
                              workbench.currentState!.revealOrigin(origin),
                          session: session,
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
      await wait(
        () =>
            key('studio-input').evaluate().isNotEmpty &&
            workbench.currentState?.c.busy == false,
        'studio',
      );
      // Tap once. WidgetTester.enterText would refocus a replaced editor.
      await tap('studio-input');
      final field = key('studio-input');
      final focus = t.widget<TextField>(field).focusNode!;
      expect(focus.hasPrimaryFocus, isTrue);
      await t.pump();
      t.testTextInput.enterText('a');
      await t.pump();
      await t.pump();
      expect(focus.hasPrimaryFocus, isTrue, reason: 'first letter');
      expect(t.testTextInput.hasAnyClients, isTrue);
      t.testTextInput.enterText('ab');
      await t.pump();
      expect(input('studio-input'), 'ab');
      t.testTextInput.enterText('');
      await t.pump();
      await t.pump();
      expect(focus.hasPrimaryFocus, isTrue, reason: 'last letter removed');
      expect(input('studio-input'), isEmpty);
      const composing = TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      t.testTextInput.updateEditingValue(composing);
      await t.pump();
      await t.pump(const Duration(milliseconds: 700));
      expect(t.widget<TextField>(field).controller!.value, composing);
      expect(focus.hasPrimaryFocus, isTrue, reason: 'IME composition');
      expect(key('studio-preview-task'), findsNothing);
      await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await t.sendKeyEvent(LogicalKeyboardKey.keyN);
      await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await t.pump(const Duration(milliseconds: 200));
      await wait(
        () => !workbench.currentState!.c.busy,
        'composition protected',
      );
      expect(
        t.widget<TextField>(field).controller!.value,
        composing,
        reason: 'do not switch chats while choosing the first character',
      );
      expect(workbench.currentState!.c.room, isNull);
      t.testTextInput.enterText('你');
      await t.pump();
      await t.pump(const Duration(milliseconds: 700));
      await wait(
        () =>
            !workbench.currentState!.c.busy &&
            workbench.currentState!.c.room?.draft == '你',
        'first autosave',
      );
      expect(focus.hasPrimaryFocus, isTrue, reason: 'first autosave');
      t.testTextInput.enterText('你好');
      await t.pump();
      expect(input('studio-input'), '你好');
      expect(find.text('预览任务'), findsNothing);
      expect(key('studio-preview-task'), findsNothing);
      expect(find.textContaining('草稿已保存'), findsNothing);
      expect(find.text('草稿未保存'), findsNothing);
      expect(key('studio-send'), findsOneWidget);
      expect(workbench.currentState!.c.room!.turns, isEmpty);

      // An explicit request may open a local workbench without a model.
      // Neither the button nor the shortcut grants file or inference access.
      const inquiry = '帮我调研三个开源 Agent 框架';
      await t.enterText(field, inquiry);
      await t.pumpAndSettle();
      final staleOpen = t
          .widget<FilledButton>(key('studio-open-task'))
          .onPressed!;
      await tap('studio-chat-only');
      expect(key('studio-open-task'), findsNothing);
      expect(key('studio-send'), findsOneWidget);
      expect(input('studio-input'), inquiry);
      staleOpen();
      await t.pumpAndSettle();
      expect(key('read-file'), findsNothing);
      expect(workbench.currentState!.c.room!.turns, isEmpty);
      await t.enterText(field, '$inquiry。');
      await t.pump(const Duration(milliseconds: 651));
      expect(workbench.currentState!.c.savingEditor, isTrue);
      expect(
        t.widget<FilledButton>(key('studio-open-task')).onPressed,
        isNotNull,
      );
      expect(find.text('查阅资料'), findsOneWidget);
      expect(find.textContaining('先核对任务'), findsNothing);
      await tap('studio-open-task');
      await wait(() => key('read-file').evaluate().isNotEmpty, 'direct reader');
      expect(find.byType(TaskPreview), findsNothing);
      expect(workbench.currentState!.c.room!.draft, '$inquiry。');
      expect(workbench.currentState!.c.room!.turns, isEmpty);
      await t.tap(find.text('关闭').last);
      await wait(
        () => find.byType(AssistantDesk).evaluate().isEmpty,
        'reader returned',
      );
      await t.pumpAndSettle();
      final oldTarget = debugDefaultTargetPlatformOverride;
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        const sales = '请分析销售明细，生成月度趋势和 Excel 与 Word 报告';
        await t.enterText(field, sales);
        await t.pumpAndSettle();
        await wait(
          () =>
              t.widget<FilledButton>(key('studio-open-task')).onPressed != null,
          'sales enabled',
        );
        await t.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        await t.sendKeyEvent(LogicalKeyboardKey.enter);
        await t.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        await wait(
          () =>
              key('sales-request').evaluate().isNotEmpty &&
              t.widget<TextField>(key('sales-request')).enabled == true,
          'direct sales',
        );
        expect(input('sales-request'), sales);
        final sessionHead = workbench.currentState!.c.room!.head;
        final owner = workbench.currentState!.c.project!;
        Future<List<studio.AssistantRun>> ledger() =>
            studio.studioAssistantRuns(
              handle: handle,
              scope: studio.StudioToolScope(
                projectId: owner.id,
                projectRevision: owner.revision,
                sessionId: sessionHead.id,
                sessionRevision: sessionHead.revision,
              ),
            );
        final started = (await t.runAsync(ledger))!.first;
        expect(started.stages.single.step.tool, 'sales');
        expect(started.stages.single.phase, 'started');
        expect(find.byType(TaskPreview), findsNothing);
        expect(workbench.currentState!.c.room!.turns, isEmpty);
        await t.pumpAndSettle();
        await t.tap(find.text('关闭').last);
        await wait(
          () => find.byType(AssistantDesk).evaluate().isEmpty,
          'sales returned',
        );
        await t.pumpAndSettle();
        await wait(
          () => key('studio-resume-assistant').evaluate().isNotEmpty,
          'recover in chat',
        );
        expect(
          (await t.runAsync(ledger))!.first.stages.single.phase,
          'waiting',
        );
        await tap('studio-resume-assistant');
        await wait(
          () => key('execute-sales').evaluate().isNotEmpty,
          'original sales stage',
        );
        expect(key('sales-files'), findsNothing);
        expect((await t.runAsync(ledger))!.first.id, started.id);
        await t.tap(find.text('关闭').last);
        await t.pumpAndSettle();
        expect(input('studio-input'), sales);
        await t.enterText(field, '用终端排序去重');
        await t.pump();
        await tap('studio-open-task');
        await wait(
          () => key('filter-input').evaluate().isNotEmpty,
          'safe filter',
        );
        await t.pump(const Duration(milliseconds: 400));
        await t.enterText(key('filter-input'), 'b\na\nb\n');
        await t.pump();
        await tap('filter-run');
        await wait(
          () => key('filter-result').evaluate().isNotEmpty,
          'terminal output',
        );
        expect(t.widget<SelectableText>(key('filter-result')).data, 'a\nb\n');
        await t.tap(find.text('关闭').last);
        await t.pumpAndSettle();
        await t.enterText(field, '打开 https://doc.rust-lang.org/book/');
        await t.pump();
        await tap('studio-open-task');
        await wait(
          () => find.text('仅允许此次访问').evaluate().isNotEmpty,
          'browser requests explicit approval',
        );
        await t.pump(const Duration(milliseconds: 360));
        await t.tap(find.text('取消').last);
        await t.pumpAndSettle();
        await t.tap(find.text('关闭').last);
        await wait(
          () => find.byType(AssistantDesk).evaluate().isEmpty,
          'browser closed without request',
        );
        await t.pumpAndSettle();
        expect(workbench.currentState!.c.room!.turns, isEmpty);
      } finally {
        debugDefaultTargetPlatformOverride = oldTarget;
      }

      Future<void> preview(String text) async {
        await t.enterText(key('studio-input'), text);
        await t.pump();
        await tap('studio-add');
        await tap('studio-preview-task');
      }

      const original = '起草一份本周工作简报';
      await preview('[仅本机] $original');
      expect(find.byType(TaskPreview), findsNothing);
      session.remember('另一份草稿', '不覆盖');
      await preview(original);
      await wait(
        () => find.byType(TaskPreview).evaluate().isNotEmpty,
        'occupied',
      );
      expect(t.widget<TaskPreview>(find.byType(TaskPreview)).text, original);
      expect(key('task-to-goal'), findsNothing);
      expect(session.draft, ('另一份草稿', '不覆盖'));
      await t.pump(const Duration(milliseconds: 400));
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue, reason: 'return from task preview');
      expect(t.testTextInput.hasAnyClients, isTrue);
      t.testTextInput.enterText('$original。');
      await t.pump();
      expect(input('studio-input'), '$original。');
      t.testTextInput.enterText(original);
      await t.pump();
      session.remember('', '');
      await tap('studio-add');
      await tap('studio-preview-task');
      await wait(() => key('task-to-goal').evaluate().isNotEmpty, 'review');
      final stale = workbench.currentState!.c.room!;
      const revised = '起草一份新版销售简报';
      await t.runAsync(
        () => studio.checkpointStudioEditor(
          handle: handle,
          projectId: stale.head.projectId,
          id: stale.head.id,
          revision: stale.head.revision,
          draft: revised,
          preferences: stale.preferences!,
        ),
      );
      await tap('task-to-goal');
      await wait(
        () => find.textContaining('原会话或项目已变化').evaluate().isNotEmpty,
        'stale rejection',
      );
      expect(session.draft, isNull);
      expect(key('goal-objective'), findsNothing);
      await t.runAsync(() => workbench.currentState!.c.open(stale.head.id));
      await t.pump();
      await preview(revised);
      await wait(
        () => key('task-change-intent').evaluate().isNotEmpty,
        'sales plan',
      );
      expect(find.text('预览销售分析'), findsNothing);
      expect(
        t.widget<DropdownButton<TaskIntent>>(key('task-change-intent')).value,
        TaskIntent.sales,
      );
      await tap('task-change-intent');
      await t.tap(find.text('文档与网页').last);
      await t.pumpAndSettle();
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      expect(focus.hasPrimaryFocus, isTrue);
      expect(find.text('预览文档与网页'), findsNothing);
      await tap('studio-model');
      await wait(
        () => find.byType(StudioModelPicker).evaluate().isNotEmpty,
        'task model preference',
      );
      expect(
        t.widget<StudioModelPicker>(find.byType(StudioModelPicker)).purpose,
        RoutePurpose.reading,
      );
      Navigator.pop(t.element(find.byType(StudioModelPicker)));
      await t.pumpAndSettle();
      await tap('studio-add');
      await tap('studio-preview-task');
      await wait(
        () => key('task-change-intent').evaluate().isNotEmpty,
        'restored intent',
      );
      expect(
        t.widget<DropdownButton<TaskIntent>>(key('task-change-intent')).value,
        TaskIntent.research,
      );
      expect(workbench.currentState!.c.room!.turns, isEmpty);
      await t.pump(const Duration(milliseconds: 350));
      await t.tap(find.text('取消'));
      await t.pumpAndSettle();
      await t.enterText(field, '分析每月销售额');
      await t.pump();
      expect(find.text('预览销售分析'), findsNothing);
      await preview(revised);
      await wait(
        () => key('task-change-intent').evaluate().isNotEmpty,
        'reset intent',
      );
      await t.pump(const Duration(milliseconds: 350));
      await tap('task-change-intent');
      await t.tap(find.text('写作与整理').last);
      await t.pumpAndSettle();
      expect(
        find.text('1. ${TaskIntent.writing.outline.first}'),
        findsOneWidget,
      );
      expect(key('task-to-sales'), findsNothing);
      await tap('task-to-goal');
      await wait(
        () => key('goal-objective').evaluate().isNotEmpty,
        'draft handoff',
      );
      expect(input('goal-objective'), revised);
      expect(await t.runAsync(journal.list), isEmpty);
      expect(session.draft, isNull);
      await tap('goal-use-outline');
      await wait(
        () => key('goal-proposal').evaluate().isNotEmpty,
        'local proposal',
      );
      expect(input('goal-proposal'), TaskIntent.writing.outline.join('\n'));
      final row = (await t.runAsync(journal.list))!.single;
      final goal = (await t.runAsync(() => journal.load(row.id)))!;
      expect(goal.origin, row.origin);
      expect(goal.origin!.sessionId, stale.head.id);
      expect(goal.pending, isNull);
      expect(goal.steps, isEmpty);
      expect(goal.outputs, isEmpty);
      expect(goal.modelId, isNull);
      await tap('goal-rules');
      await t.tap(find.text('JSON'));
      await t.pump();
      await t.enterText(key('rules-names'), 'title\nsummary');
      await tap('rules-correction');
      await tap('rules-save');
      await wait(
        () => find.textContaining('本机允许纠正一次').evaluate().isNotEmpty,
        'rules',
      );
      final withRules = (await t.runAsync(() => journal.load(row.id)))!;
      expect(withRules.delivery!.rules.fields, ['title', 'summary']);
      expect(withRules.delivery!.rules.repairOnce, isTrue);
      expect(withRules.outputs, isEmpty);
      expect(withRules.pending, isNull);
      expect(find.text('交给自有设备执行'), findsNothing);
      await tap('goal-back-studio');
      await wait(
        () => key('studio-input').evaluate().isNotEmpty,
        'return to linked chat',
      );
      expect(input('studio-input'), goal.objective);
      expect(workbench.currentState!.c.room!.turns, isEmpty);
      await tap('studio-linked-goal');
      await wait(
        () => key('goal-proposal').evaluate().isNotEmpty,
        'in-chat progress',
      );
      expect(input('goal-proposal'), TaskIntent.writing.outline.join('\n'));
      expect(find.textContaining('本机允许纠正一次'), findsOneWidget);
      await tap('goal-back-studio');
      await wait(
        () => key('studio-input').evaluate().isNotEmpty,
        'return after progress',
      );
      await tap('studio-add');
      await tap('studio-preview-task');
      await tap('task-open-linked');
      await wait(
        () => key('goal-proposal').evaluate().isNotEmpty,
        'existing goal reopen',
      );
      expect(input('goal-proposal'), TaskIntent.writing.outline.join('\n'));
      expect((await t.runAsync(journal.list))!.single.id, row.id);
      await t.pumpWidget(const SizedBox());
    },
  );
}
