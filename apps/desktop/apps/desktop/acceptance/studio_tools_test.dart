import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  final root = env['ORANGE_TOOL_TEST']!;
  final port = int.parse(env['ORANGE_TOOL_PORT']!);
  late String h;
  late ExtensionPlugin plugin;
  int count() => File('$root/count').lengthSync();
  Future<void> connect() async {
    h = (await openPersonalProfile('$root/client')).handle;
  }

  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-tools-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(env['ORANGE_GOAL_BRIDGE']!),
    );
    await connect();
    final tools = await discoverExtensions(handle: h, port: port);
    final metric = tools.singleWhere((t) => t.name == 'text_metrics');
    final installed = await installExtension(handle: h, pin: metric.pin);
    await changeExtension(
      handle: h,
      pin: metric.pin,
      revision: installed.revision,
      action: 'enable',
    );
    plugin = (await listExtensions(handle: h)).single;
  });
  tearDownAll(() async {
    await host.closeHost(handle: h);
  });

  test('project reviews cannot cross sessions, export, survive edits or replay unclear outcomes', () async {
    Future<StudioProject> project() async =>
        (await studioProjects(handle: h)).single;
    final id = (await project()).id;
    final one = await createStudioSession(handle: h, projectId: id);
    final two = await createStudioSession(handle: h, projectId: id);
    var first = toolScope(await project(), one.head);
    Future<StudioToolScope> second() async =>
        toolScope(await project(), two.head);
    Future<ExtensionReview> review(StudioToolScope s) => reviewExtensionCall(
      handle: h,
      pin: plugin.tool.pin,
      revision: plugin.revision,
      arguments: jsonEncode({'text': '临时文本'}),
      bytes: [],
      scope: s,
    );
    Future<ExtensionAnswer> send(ExtensionReview r, StudioToolScope? s) =>
        confirmExtensionCall(handle: h, id: r.id, digest: r.digest, scope: s);
    Future<List<StudioToolEvent>> log(StudioToolScope s) =>
        studioToolHistory(handle: h, scope: s);
    Future<void> edit(String op) => changeStudioSession(
      handle: h,
      id: first.sessionId!,
      revision: first.sessionRevision!,
      action: op,
      value: '新名字',
    );
    Future<StudioToolScope> current() async => toolScope(
      await project(),
      (await openStudioSession(handle: h, id: first.sessionId!)).head,
    );
    Matcher denied(String code) =>
        throwsA(isA<host.BridgeError>().having((e) => e.code, 'code', code));
    await expectLater(
      send(await review(first), await second()),
      denied('MCP_CHANGED'),
    );
    await expectLater(send(await review(first), null), denied('MCP_CHANGED'));
    final stale = await review(first);
    await edit('rename');
    await expectLater(send(stale, first), denied('STUDIO_CHANGED'));
    expect(count(), 0);
    first = await current();
    final r = await review(first);
    final answer = await send(r, first);
    expect(jsonDecode(answer.structured!)['characters'], 4);
    await expectLater(send(r, first), denied('MCP_CHANGED'));
    Future<String> source(StudioToolScope? s) => readExtensionSource(
      handle: h,
      id: r.id,
      pin: answer.pin,
      revision: answer.revision,
      scope: s,
    );
    expect(await source(first), answer.text);
    await expectLater(source(await second()), denied('MCP_CHANGED'));
    await expectLater(source(null), denied('MCP_CHANGED'));
    await expectLater(
      previewExtensionCompute(
        handle: h,
        outputId: r.id,
        destination: 'pool',
        task: '总结',
        excerpt: answer.text,
      ),
      denied('MCP_TRANSFER_CHANGED'),
    );
    expect((await log(first)).single.id, r.id);
    expect(await log(await second()), isEmpty);
    expect(await log(toolScope(await project(), null)), isEmpty);
    expect(await extensionHistory(handle: h, pin: plugin.tool.pin), isEmpty);
    await edit('archive');
    await expectLater(source(first), denied('STUDIO_CHANGED'));
    await expectLater(log(first), denied('STUDIO_CHANGED'));
    first = await current();
    await edit('restore');
    first = await current();
    expect(count(), 1);
    final hold = File('$root/hold')..createSync();
    final pending = await review(first);
    final response = expectLater(
      send(pending, first),
      denied('STUDIO_CHANGED'),
    );
    try {
      for (var n = 0; n < 200 && count() < 2; n++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(count(), 2);
      await edit('rename');
    } finally {
      hold.deleteSync();
    }
    await response;
    first = await current();
    expect((await log(first)).first.state, 'unknown');
    final drop = File('$root/drop')..createSync();
    final lost = await review(first);
    await expectLater(send(lost, first), denied('MCP_UNCONFIRMED'));
    drop.deleteSync();
    await host.closeHost(handle: h);
    await connect();
    await expectLater(send(lost, first), denied('MCP_CHANGED'));
    final rows = await log(first);
    final pendingIndex = await studioTaskRecovery(
      handle: h,
      projectId: id,
      revision: (await project()).revision,
    );
    expect(
      pendingIndex.tools.map((r) => r.id),
      unorderedEquals([pending.id, lost.id]),
    );
    expect(
      pendingIndex.tools.every(
        (r) =>
            r.kind == 'mcp' &&
            r.state == 'unknown' &&
            r.head?.id == one.head.id,
      ),
      isTrue,
    );
    expect(
      rows.where((row) => row.state == 'unknown').map((e) => e.id),
      unorderedEquals([pending.id, lost.id]),
    );
    expect(rows.last.state, 'completed');
    expect(
      (await extensionHistory(
        handle: h,
        pin: plugin.tool.pin,
        scope: first,
      )).length,
      3,
    );
    await edit('delete');
    await expectLater(log(first), denied('STUDIO_CHANGED'));
    expect(await extensionHistory(handle: h, pin: plugin.tool.pin), isEmpty);
    expect(count(), 3);
  });
  testWidgets(
    'chat opens scoped tools with blank input, one approval, and read-only history',
    (t) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(1360, 1050);
      final session = TextGoalSession(h);
      final studio = GlobalKey<StudioPanelState>();
      Finder key(String k) => find.byKey(ValueKey(k));
      Future<void> wait(Finder f) async {
        final watch = Stopwatch()..start();
        while (f.evaluate().isEmpty ||
            studio.currentState?.c.busy == true ||
            find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
          if (watch.elapsed > const Duration(seconds: 12)) {
            final note = t.widgetList<Text>(key('mcp-note')).firstOrNull;
            fail(
              'missing $f notice=${note?.data} ${t.widgetList<Text>(find.byType(Text)).map((e) => e.data).toList().reversed.take(8)}',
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
        const task = '打开 MCP 工具，统计字数。草稿不可发送';
        await t.enterText(key('studio-input'), task);
        await t.pump();
        await tap(key('studio-add'));
        await tap(key('studio-preview-task'));
        await tap(key('task-to-tools'));
        await tap(key('plugin-text_metrics-$port'));
        await wait(key('mcp-text'));
        expect(t.widget<TextField>(key('mcp-text')).controller!.text, isEmpty);
        await t.enterText(key('mcp-text'), '人工填写');
        await tap(find.text('预览本次调用'));
        await wait(key('mcp-reviewed'));
        expect(
          jsonDecode(t.widget<SelectableText>(key('mcp-reviewed')).data!),
          {'text': '人工填写'},
        );
        expect(count(), 3);
        await tap(find.text('仅批准本次调用'));
        await wait(key('mcp-answer'));
        expect(key('mcp-project-source'), findsOneWidget);
        await tap(find.text('返回工具列表'));
        await tap(key('studio-tool-log'));
        await wait(find.text('本会话的工具记录'));
        expect(find.text('MCP · text_metrics'), findsOneWidget);
        expect(find.text('已收到工具结果'), findsOneWidget);
        expect(studio.currentState!.c.room!.draft, task);
        expect(count(), 4);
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
