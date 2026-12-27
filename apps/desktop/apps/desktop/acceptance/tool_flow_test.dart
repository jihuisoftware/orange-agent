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
    Future<void> visible() => checkExtensionFlowOutput(
      handle: h,
      scope: scope,
      id: last,
      outputId: answer.id,
    );
    await visible();
    await setEnabled(skill, false);
    await expectLater(visible(), denied('MCP_SKILL'));
    await expectLater(
      completeExtensionFlow(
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
        await tap(key('studio-preview-task'));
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
}
