import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/desktop_connection.dart';
import 'package:orange_desktop/extensions_panel.dart';
import 'package:orange_desktop/personal_navigation.dart';
import 'package:orange_desktop/src/rust/api/extensions.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/studio_tools.dart';
import 'package:orange_desktop/text_goal_session.dart';
import 'package:orange_desktop/tool_flow_plan.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_TOOL_TEST']!;
  final port = int.parse(env['ORANGE_TOOL_PORT']!);
  late String h;
  late List<FlowBinding> bindings;
  int count() => File('$root/count').lengthSync();
  Future<void> connect() async {
    h = (await openPersonalProfile('$root/client')).handle;
  }

  Future<StudioProject> project() async =>
      (await studioProjects(handle: h)).single;
  Future<void> readBindings() async {
    final tools = await listExtensions(handle: h);
    bindings = [
      for (final name in ['text_metrics', 'csv_profile'])
        flowBinding(tools.singleWhere((p) => p.tool.name == name))!,
    ];
  }

  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-tools-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_GOAL_BRIDGE']!),
    );
    await connect();
    final tools = await discoverExtensions(handle: h, port: port);
    for (final name in ['text_metrics', 'csv_profile']) {
      final tool = tools.singleWhere((t) => t.name == name);
      final p = await installExtension(handle: h, pin: tool.pin);
      await changeExtension(
        handle: h,
        pin: p.tool.pin,
        revision: p.revision,
        action: 'enable',
      );
    }
    await readBindings();
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
  });

  Matcher denied(String code) =>
      throwsA(isA<host.BridgeError>().having((e) => e.code, 'code', code));
  const data = 'item,qty\norange,42\npear,';
  test('offline planning respects order, negation and a separate Skill', () {
    final sequence = ToolFlowIntent.suggest('先提取 Markdown 待办，再统计字数，最后总结')!;
    expect(sequence.names, ['markdown_tasks', 'text_metrics']);
    expect(sequence.summary, isTrue);
    expect(ToolFlowIntent.suggest('不要统计字数，工作流只做 CSV 检查')!.names, isEmpty);
    expect(ToolFlowIntent.suggest('查看新闻'), isNull);
    expect(ToolFlowIntent.suggest('工作流，先提取日历事件')!.names, ['calendar_events']);
  });
  test('resume exact unclaimed tail, freeze unknown across restart and reject stale tools and templates', () async {
    final projectId = (await project()).id;
    final a = await createStudioSession(handle: h, projectId: projectId);
    final b = await createStudioSession(handle: h, projectId: projectId);
    final scope = toolScope(await project(), a.head);
    final other = toolScope(await project(), b.head);
    Future<List<ExtensionReview>> preview(
      String id,
      String text, {
      host.LocalSkillChoice? skill,
    }) => reviewExtensionFlow(
      handle: h,
      scope: scope,
      id: id,
      steps: skill == null ? bindings : [bindings.first],
      material: text,
      skillDigest: skill?.digest,
      skillRevision: skill?.revision,
    );
    Future<ExtensionAnswer> send(ExtensionReview r, {StudioToolScope? from}) =>
        confirmExtensionCall(
          handle: h,
          id: r.id,
          digest: r.digest,
          scope: from ?? scope,
        );
    Future<ExtensionFlow> flow(String id) async => (await extensionFlows(
      handle: h,
      scope: scope,
    )).singleWhere((r) => r.id == id);
    final id = freshFlowId();
    Future<List<ToolRecovery>> pendingTools() async =>
        (await studioTaskRecovery(
          handle: h,
          projectId: projectId,
          revision: (await project()).revision,
        )).tools;
    await expectLater(preview(id, '[仅本机] $data'), denied('TEXT_LOCAL_ONLY'));
    expect(await extensionFlows(handle: h, scope: scope), isEmpty);
    final steps = await preview(id, data);
    expect(steps, hasLength(2));
    expect(await extensionFlows(handle: h, scope: other), isEmpty);
    await expectLater(send(steps.last), denied('MCP_CHANGED'));
    await expectLater(send(steps.first, from: other), denied('MCP_CHANGED'));
    expect(count(), 0);
    final batch = await preview(id, data);
    final first = await send(batch.first);
    expect(jsonDecode(first.structured!)['characters'], data.length);
    expect((await flow(id)).calls, [first.id]);
    final paused = (await pendingTools()).single;
    expect(
      (paused.head, paused.id, paused.completed, paused.total, paused.state),
      (a.head, id, 1, 2, 'ready'),
    );
    expect(count(), 1);
    await host.closeHost(handle: h);
    await connect();
    await expectLater(send(batch.last), denied('MCP_CHANGED'));
    await expectLater(preview(id, '$data 2'), denied('MCP_FLOW_INPUT'));
    await expectLater(preview(freshFlowId(), data), denied('MCP_FLOW_EXISTS'));
    final remaining = (await preview(id, data)).single;
    expect(remaining.plugin.tool.name, 'csv_profile');
    expect(jsonDecode(remaining.arguments), {'csv': data});
    final result = await send(remaining);
    final value = jsonDecode(result.structured!);
    expect(value['rows'], 2);
    expect(value['empty'], [0, 1]);
    expect((await flow(id)).state, 'completed');
    expect(await pendingTools(), isEmpty);
    await expectLater(preview(id, data), denied('MCP_FLOW_CHANGED'));
    await expectLater(send(remaining), denied('MCP_CHANGED'));
    expect(count(), 2);
    final lost = freshFlowId();
    final pending = await preview(lost, '$data 3');
    final drop = File('$root/drop')..createSync();
    try {
      await expectLater(send(pending.first), denied('MCP_UNCONFIRMED'));
    } finally {
      drop.deleteSync();
    }
    await expectLater(send(pending.last), denied('MCP_FLOW_CHANGED'));
    await host.closeHost(handle: h);
    await connect();
    final unknown = await flow(lost);
    await expectLater(
      reviseExtensionFlow(
        handle: h,
        scope: scope,
        expected: unknown,
        remaining: [bindings.last],
      ),
      denied('MCP_FLOW_CHANGED'),
    );
    expect(unknown.state, 'unknown');
    expect(unknown.calls, [pending.first.id]);
    final grouped = (await pendingTools()).single;
    expect(
      (grouped.kind, grouped.state, grouped.pendingCall),
      ('flow', 'unknown', pending.first.id),
    );
    await expectLater(preview(lost, '$data 3'), denied('MCP_FLOW_CHANGED'));
    await expectLater(
      preview(freshFlowId(), '$data 3'),
      denied('MCP_FLOW_EXISTS'),
    );
    await expectLater(
      cancelExtensionFlow(handle: h, scope: scope, id: lost),
      denied('MCP_FLOW_CHANGED'),
    );
    final log = await studioToolHistory(handle: h, scope: scope);
    expect(
      log.where((r) => r.state == 'unknown').map((r) => r.id),
      unorderedEquals([lost, pending.first.id]),
    );
    expect(count(), 3);

    final cancelled = freshFlowId();
    final revoked = await preview(cancelled, '$data 4');
    final p = bindings.last;
    await changeExtension(
      handle: h,
      pin: p.pin,
      revision: p.revision,
      action: 'disable',
    );
    final disabled = (await listExtensions(handle: h))
        .singleWhere((v) => v.tool.pin == p.pin);
    await changeExtension(
      handle: h,
      pin: p.pin,
      revision: disabled.revision,
      action: 'enable',
    );
    await expectLater(send(revoked.first), denied('MCP_CHANGED'));
    await expectLater(
      preview(cancelled, '$data 4'),
      denied('MCP_FLOW_CHANGED'),
    );
    await cancelExtensionFlow(handle: h, scope: scope, id: cancelled);
    expect((await flow(cancelled)).state, 'cancelled');
    await readBindings();
    expect(count(), 3);

    Future<host.LocalSkillChoice> choice() async => (await host.listLocalSkills(
      handle: h,
    )).firstWhere((s) => s.tools.isEmpty && s.skillId == 'orange.text-summary');
    Future<void> setEnabled(host.LocalSkillChoice s, bool on) async {
      await host.setLocalSkillEnabled(
        handle: h,
        skillId: s.skillId,
        version: s.version,
        digest: s.digest,
        expectedRevision: s.revision,
        enabled: on,
      );
    }

    final initial = await choice();
    if (!initial.enabled) await setEnabled(initial, true);
    final skill = await choice();
    final last = freshFlowId();
    final answer = await send(
      (await preview(last, 'synthetic sample', skill: skill)).single,
    );
    expect((await flow(last)).completed, 1);
    expect((await flow(last)).state, 'ready');
    Future<void> visible() => checkExtensionFlowOutputV2(
      handle: h,
      scope: scope,
      id: last,
      outputId: answer.id,
    );
    await visible();
    await setEnabled(skill, false);
    await expectLater(visible(), denied('MCP_SKILL'));
    await expectLater(
      completeReviewedFlowV2(
        codex: false,
        handle: h,
        scope: scope,
        id: last,
        outputId: answer.id,
        skillDigest: skill.digest,
        skillRevision: skill.revision,
        requestId: 'no-model',
        modelId: 'no-model',
      ),
      denied('MCP_SKILL'),
    );
    expect((await flow(last)).calls, [answer.id]);
    expect((await pendingTools()).map((r) => r.state), ['unknown', 'skill']);
    expect(count(), 4);
    await changeStudioSession(
      handle: h,
      id: a.head.id,
      revision: a.head.revision,
      action: 'delete',
      value: '',
    );
    await expectLater(
      extensionFlows(handle: h, scope: scope),
      denied('STUDIO_CHANGED'),
    );
    expect(await pendingTools(), isEmpty);
    expect(
      await extensionFlows(handle: h, scope: toolScope(await project(), null)),
      isEmpty,
    );
    // No copy of the raw argument or result should have been persisted.
    stdout.writeln(
      'FLOW_RECOVERY completed=2 dropped=1 skill_revoked=1 replay=0',
    );
  });

  testWidgets(
    'chat plan, two distinct approvals, automatic order and scoped status',
    (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1400, 1160);
      final studio = GlobalKey<StudioPanelState>();
      final session = TextGoalSession(h);
      Finder key(String name) => find.byKey(ValueKey(name));
      Future<void> wait(Finder f) async {
        final time = Stopwatch()..start();
        while (f.evaluate().isEmpty ||
            studio.currentState?.c.busy == true ||
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
          if (time.elapsed > const Duration(seconds: 12)) {
            fail(
              'missing $f / ${t.widgetList<Text>(find.byType(Text)).map((v) => v.data).toList().reversed.take(18)}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pump(const Duration(milliseconds: 350));
        await t.tap(f.hitTestable());
        await t.pump();
      }

      try {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: PersonalNavigation(
                showModels: true,
                workbench: true,
                startInStudio: true,
                child: WorkbenchPage(
                  PersonalSection.studio,
                  child: SectionTarget(
                    PersonalSection.studio,
                    child: StudioPanel(
                      key: studio,
                      gateway: ChatGateway(h),
                      modelReady: false,
                      workspaces: const [],
                      goalSession: session,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await wait(key('studio-input'));
        const request = '创建一个工作流，先统计字数，再检查 CSV 表头和空值。';
        await t.enterText(key('studio-input'), request);
        await t.pump();
        await tap(key('studio-add'));
        await tap(key('studio-preview-task'));
        await wait(key('task-tool-status'));
        expect(t.widget<Text>(key('task-tool-status')).data, contains('2 / 2'));
        expect(count(), 4);
        await tap(key('task-to-flow'));
        await wait(key('flow-step-1'));
        expect(
          t.widget<TextField>(key('flow-material')).controller!.text,
          isEmpty,
        );
        await t.enterText(key('flow-material'), data);
        await tap(key('flow-preview'));
        await wait(key('flow-approve-0'));
        expect(t.widget<FilledButton>(key('flow-run')).onPressed, isNull);
        expect(
          t.widget<CheckboxListTile>(key('flow-approve-1')).onChanged,
          isNull,
        );
        for (final i in [0, 1]) {
          expect(
            jsonDecode(
              t.widget<SelectableText>(key('flow-arguments-$i')).data!,
            ),
            {i == 0 ? 'text' : 'csv': data},
          );
          await tap(key('flow-approve-$i'));
        }
        expect(count(), 4);
        await tap(key('flow-run'));
        await wait(key('flow-output-1'));
        expect(
          t.widget<SelectableText>(key('flow-output-0')).data!,
          contains('3 行'),
        );
        expect(
          t.widget<SelectableText>(key('flow-output-1')).data!,
          contains('第 2 列缺 1 项'),
        );
        expect(count(), 6);
        await tap(find.text('清除临时资料并返回列表'));
        expect(find.textContaining('已完成 · 2/2'), findsOneWidget);
        expect(find.textContaining('第 2 列缺 1 项'), findsNothing);
        expect(studio.currentState!.c.room!.draft, request);
        await tap(find.textContaining('已完成 · 2/2'));
        await tap(find.text('复用步骤，处理新资料'));
        await wait(key('flow-step-1'));
        expect(
          t.widget<TextField>(key('flow-material')).controller!.text,
          isEmpty,
        );
        await t.enterText(key('flow-material'), 'temporary copy');
        await tap(key('flow-preview'));
        await wait(key('flow-approve-0'));
        await tap(key('flow-close'));
        await t.pump(const Duration(milliseconds: 400));
        await tap(key('studio-flow-link'));
        await wait(find.text('继续未派发的步骤'));
        expect(key('flow-approve-0'), findsNothing);
        expect(count(), 6);
        await tap(key('flow-close'));
        await t.pump(const Duration(milliseconds: 400));
        await tap(key('studio-activity'));
        await tap(key('resume-index'));
        await tap(find.textContaining('插件工作流 ·'));
        await tap(find.text('继续未派发的步骤'));
        await wait(key('flow-material'));
        expect(
          t.widget<TextField>(key('flow-material')).controller!.text,
          isEmpty,
        );
        expect(key('flow-approve-0'), findsNothing);
        expect(count(), 6);
        await t.enterText(key('flow-material'), 'temporary copy');
        stdout.writeln(
          'FLOW_INDEX reopened=true grouped_unknown=true carried_input=false dispatch=0',
        );
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await t.pump();
        expect(key('flow-material'), findsNothing);
        expect(find.textContaining('temporary copy'), findsNothing);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(count(), 6);
        stdout.writeln(
          'FLOW_UI approved=2 completed=2 original_preserved=true',
        );
      } finally {
        await t.pumpWidget(const SizedBox());
        session.dispose();
        t.view.resetPhysicalSize();
        t.view.resetDevicePixelRatio();
        debugDefaultTargetPlatformOverride = null;
      }
    },
  );

  testWidgets(
    'confirmed CSV failure can only spend the unused slot after a fresh review',
    (t) async {
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1200, 1120);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      final scope = (await t.runAsync(() async {
        final session = await createStudioSession(
          handle: h,
          projectId: (await project()).id,
        );
        final scope = toolScope(await project(), session.head);
        final tools = await discoverExtensions(handle: h, port: port);
        final md = tools.singleWhere((t) => t.name == 'markdown_tasks');
        final plugin = await installExtension(handle: h, pin: md.pin);
        final before = await FlowInventory.read(h, scope);
        final blocked = before.suggest(
          const ToolFlowIntent([
            'text_metrics',
            'markdown_tasks',
            'calendar_events',
          ], false),
        );
        expect(blocked.steps.single.name, 'text_metrics');
        expect(blocked.issues, [contains('未启用'), contains('未安装')]);
        await changeExtension(
          handle: h,
          pin: md.pin,
          revision: plugin.revision,
          action: 'enable',
        );
        return scope;
      }))!;
      final intent = ToolFlowIntent.suggest(
        '先统计字数，再检查 CSV 表头，最后提取 Markdown 待办',
      )!;
      expect(intent.names, ['text_metrics', 'csv_profile', 'markdown_tasks']);
      const material = 'item,qty\n- [ ] confirm oranges';
      Finder key(String k) => find.byKey(ValueKey(k));
      Future<void> wait(Finder target) async {
        final timer = Stopwatch()..start();
        while (target.evaluate().isEmpty ||
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
          if (timer.elapsed > const Duration(seconds: 10)) {
            fail(
              'Missing $target ${t.widgetList<Text>(find.byType(Text)).map((w) => w.data).toList().reversed.take(12)}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await t.pump(const Duration(milliseconds: 50));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(f);
        await t.ensureVisible(f);
        await t.pump(const Duration(milliseconds: 310));
        await t.tap(f.hitTestable());
        await t.pump();
      }

      Future<ExtensionFlow> read() async =>
          (await extensionFlows(handle: h, scope: scope)).single;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ToolFlowDialog(
              gateway: ChatGateway(h),
              scope: scope,
              current: () => true,
              seed: intent,
            ),
          ),
        ),
      );
      await wait(key('flow-step-2'));
      await t.enterText(key('flow-material'), material);
      await tap(key('flow-preview'));
      for (var i = 0; i < 3; i++) {
        await tap(key('flow-approve-$i'));
      }
      expect(count(), 6);
      await tap(key('flow-run'));
      await wait(find.text('跳过失败项，核对后续步骤'));
      final failed = (await t.runAsync(read))!;
      expect(
        (failed.completed, failed.state, failed.calls.length),
        (1, 'tool_error', 2),
      );
      expect(count(), 8);
      await t.runAsync(() async {
        final recovery = await studioTaskRecovery(
          handle: h,
          projectId: scope.projectId,
          revision: scope.projectRevision,
        );
        expect(
          recovery.tools.singleWhere((r) => r.id == failed.id).state,
          'tool_error',
        );
        Future<ExtensionFlow> change(List<FlowBinding> remaining) =>
            reviseExtensionFlow(
              handle: h,
              scope: scope,
              expected: failed,
              remaining: remaining,
            );
        await expectLater(
          change(failed.steps.skip(1).toList()),
          denied('MCP_FLOW_LIMIT'),
        );
        await expectLater(
          change([failed.steps.first]),
          denied('MCP_FLOW_REPLAY'),
        );
        await expectLater(change([failed.steps[1]]), denied('MCP_FLOW_REPLAY'));
      });
      await tap(key('flow-adjust-${failed.id}'));
      await tap(key('flow-save-adjustment'));
      await wait(key('flow-material'));
      expect(
        t.widget<TextField>(key('flow-material')).controller!.text,
        isEmpty,
      );
      expect(count(), 8);
      await t.runAsync(() async {
        await host.closeHost(handle: h);
        await connect();
        final saved = await read();
        expect(saved.calls, [failed.calls.first]);
        expect(saved.adjustments.single.failedCall, failed.calls.last);
        expect((saved.usedCalls, saved.callLimit), (2, 3));
        await expectLater(
          reviseExtensionFlow(
            handle: h,
            scope: scope,
            expected: failed,
            remaining: [failed.steps.last],
          ),
          denied('MCP_FLOW_CHANGED'),
        );
        await expectLater(
          reviewExtensionFlow(
            handle: h,
            scope: scope,
            id: saved.id,
            steps: saved.steps,
            material: 'edited',
          ),
          denied('MCP_FLOW_INPUT'),
        );
      });
      await t.pumpWidget(const SizedBox());
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ToolFlowDialog(
              gateway: ChatGateway(h),
              scope: scope,
              current: () => true,
              focus: failed.id,
            ),
          ),
        ),
      );
      await tap(find.text('继续未派发的步骤'));
      await t.enterText(key('flow-material'), material);
      await tap(key('flow-preview'));
      await wait(key('flow-approve-0'));
      expect(key('flow-approve-1'), findsNothing);
      expect(t.widget<FilledButton>(key('flow-run')).onPressed, isNull);
      expect(
        jsonDecode(t.widget<SelectableText>(key('flow-arguments-0')).data!),
        {'markdown': material},
      );
      await tap(key('flow-approve-0'));
      await tap(key('flow-run'));
      await wait(key('flow-output-0'));
      expect(
        t.widget<SelectableText>(key('flow-output-0')).data!,
        contains('confirm oranges'),
      );
      expect(count(), 9);
      await t.pumpWidget(const SizedBox());
      await t.runAsync(() async {
        final saved = await read();
        expect(
          (saved.state, saved.completed, saved.usedCalls, saved.callLimit),
          ('completed', 2, 3, 3),
        );
        final log = await studioToolHistory(handle: h, scope: scope);
        expect(
          log.where((e) => e.kind == 'mcp').map((e) => e.id),
          unorderedEquals([...failed.calls, saved.calls.last]),
        );
      });
      stdout.writeln(
        'FLOW_ADJUST retained=1 error=1 remaining=1 approvals=fresh used=3/3 replay=0',
      );

      final summaryId = freshFlowId();
      final original = (await t.runAsync(() async {
        Future<host.LocalSkillChoice> choice() async =>
            (await host.listLocalSkills(handle: h))
                .firstWhere((s) => s.skillId == 'orange.text-summary');
        final before = await choice();
        if (!before.enabled) {
          await host.setLocalSkillEnabled(
            handle: h,
            skillId: before.skillId,
            version: before.version,
            digest: before.digest,
            expectedRevision: before.revision,
            enabled: true,
          );
        }
        final skill = await choice();
        await readBindings();
        final ticket = (await reviewExtensionFlow(
          handle: h,
          scope: scope,
          id: summaryId,
          steps: [bindings.first],
          material: 'summary recovery input',
          skillDigest: skill.digest,
          skillRevision: skill.revision,
        )).single;
        final result = await confirmExtensionCall(
          handle: h,
          scope: scope,
          id: ticket.id,
          digest: ticket.digest,
        );
        final value = result.text.trim().isEmpty
            ? result.structured!
            : result.text;
        await host.closeHost(handle: h);
        await connect();
        Future<void> check(StudioToolScope source, [String? copy]) =>
            checkExtensionFlowOutputV2(
              handle: h,
              scope: source,
              id: summaryId,
              outputId: ticket.id,
              supplied: copy,
            );
        await expectLater(check(scope), denied('MCP_FLOW_CHANGED'));
        await expectLater(
          check(toolScope(await project(), null), value),
          denied('MCP_FLOW_CHANGED'),
        );
        await expectLater(
          check(scope, '$value '),
          denied('MCP_FLOW_COPY_MISMATCH'),
        );
        await expectLater(
          completeReviewedFlowV2(
            handle: h,
            scope: scope,
            id: summaryId,
            outputId: ticket.id,
            skillDigest: skill.digest,
            skillRevision: skill.revision,
            requestId: 'no-model',
            modelId: 'no-model',
            codex: false,
            supplied: 'wrong',
          ),
          denied('MCP_FLOW_COPY_MISMATCH'),
        );
        await check(scope, value);
        await expectLater(check(scope), denied('MCP_FLOW_CHANGED'));
        return value;
      }))!;
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ToolFlowDialog(
              gateway: ChatGateway(h),
              scope: scope,
              current: () => true,
              focus: summaryId,
            ),
          ),
        ),
      );
      await tap(key('flow-restore-summary-$summaryId'));
      expect(
        t.widget<TextField>(key('flow-result-copy')).controller!.text,
        isEmpty,
      );
      await t.enterText(key('flow-result-copy'), original);
      await tap(key('flow-verify-copy'));
      await wait(key('flow-output-0'));
      expect(t.widget<SelectableText>(key('flow-output-0')).data, original);
      expect(find.text('批准 Orange 本机摘要一次'), findsOneWidget);
      expect(key('flow-run'), findsNothing);
      expect(count(), 10);
      await t.pumpWidget(const SizedBox());
      await t.runAsync(() async {
        final record = (await extensionFlows(
          handle: h,
          scope: scope,
        )).singleWhere((row) => row.id == summaryId);
        expect(record.calls.length, 1);
        expect(record.needsSummary, isTrue);
        await changeStudioSession(
          handle: h,
          id: scope.sessionId!,
          revision: scope.sessionRevision!,
          action: 'delete',
          value: '',
        );
      });
      stdout.writeln(
        'FLOW_SUMMARY reopened=true exact=true mismatch=denied cross_scope=denied replay=0 model=0',
      );
    },
  );
}
