import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/studio_panel.dart';
import 'package:orange_desktop/src/rust/api/studio.dart';
import 'package:orange_desktop/extensions_panel.dart';
import 'package:orange_desktop/src/rust/api/extensions.dart';

String terminalCode(String root, String name) {
  final channel = File('$root/$name').openSync();
  try {
    final data = Uint8List(128);
    final size = channel.readIntoSync(data);
    if (size < 80) throw StateError('No terminal pairing');
    return String.fromCharCodes(data, 0, size);
  } finally {
    channel.closeSync();
  }
}

void registerExtensionsUi(
  ChatGateway Function() api,
  int port, {
  String? pairingRoot,
}) {
  final paired = pairingRoot != null;
  final mode = paired ? 'paired' : 'local';
  testWidgets(
    '$mode CSV through a disabled plugin, review, result and revocation',
    (t) async {
      final gateway = api();
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = const Size(510, 670);
      addTearDown(t.view.resetPhysicalSize);
      addTearDown(t.view.resetDevicePixelRatio);
      Future<void> wait(bool Function() check) async {
        final end = DateTime.now().add(const Duration(seconds: 20));
        while (!check()) {
          if (DateTime.now().isAfter(end)) {
            fail(
              'missing extension state: ${t.widgetList<Text>(find.byType(Text)).map((w) => w.data).join(' ')}',
            );
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 40)),
          );
          await t.pump(const Duration(milliseconds: 55));
        }
      }

      Future<void> tap(Finder f) async {
        await wait(
          () =>
              f.evaluate().isNotEmpty &&
              find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        FocusManager.instance.primaryFocus?.unfocus();
        await t.pumpAndSettle();
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
      }

      final preview = Platform.environment['ORANGE_STUDIO_PREVIEW'];
      final shot = GlobalKey();
      if (preview != null) {
        await t.runAsync(() async {
          final font = FontLoader('Roboto')
            ..addFont(
              File('/System/Library/Fonts/STHeiti Light.ttc')
                  .readAsBytes()
                  .then((b) => ByteData.view(b.buffer)),
            );
          await font.load();
          final icons = FontLoader('MaterialIcons')
            ..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'));
          await icons.load();
        });
      }

      Finder field(String id) => find.byKey(ValueKey(id));
      Future<List<ExtensionPlugin>> installed() async =>
          (await t.runAsync(() => listExtensions(handle: gateway.handle)))!;
      final plugin = field('plugin-csv_profile-$port');
      String? projectId;
      if (paired) {
        t.view.physicalSize = const Size(1240, 920);
        projectId = await t.runAsync(
          () => createStudioProject(handle: gateway.handle, title: 'Tool task'),
        );
        await t.pumpWidget(
          RepaintBoundary(
            key: shot,
            child: MaterialApp(
              home: Scaffold(
                body: StudioPanel(gateway: gateway, workspaces: const []),
              ),
            ),
          ),
        );
        await tap(field('studio-projects'));
        await tap(find.text('Tool task').last);
        await wait(
          () =>
              field('studio-input').evaluate().isNotEmpty &&
              !t.widget<TextField>(field('studio-input')).readOnly,
        );
        await t.pumpAndSettle();
        await t.enterText(field('studio-input'), 'private editor draft');
        await tap(field('studio-activity'));
        await wait(
          () =>
              field('studio-tools').evaluate().isNotEmpty &&
              t.widget<TextButton>(field('studio-tools')).onPressed != null,
        );
        await tap(field('studio-tools'));
        await wait(() => field('studio-tools-close').evaluate().isNotEmpty);
        expect(find.textContaining('项目工具 · Tool task'), findsOneWidget);
      } else {
        await t.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: RepaintBoundary(
                  key: shot,
                  child: ColoredBox(
                    color: Colors.white,
                    child: ExtensionsPanel(gateway: gateway),
                  ),
                ),
              ),
            ),
          ),
        );
      }
      await wait(
        () =>
            field('mcp-port').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      if (paired) {
        await t.enterText(
          field('mcp-pair-code'),
          terminalCode(pairingRoot, 'pair-ui'),
        );
        await tap(field('mcp-pair'));
        await wait(() => field('paired-status').evaluate().isNotEmpty);
        expect(field('mcp-pair-code'), findsNothing);
        expect(find.textContaining('已配对 · 本机 $port'), findsOneWidget);
      } else {
        await t.enterText(field('mcp-port'), port.toString());
        await tap(find.text('读取工具目录'));
      }
      await tap(field('inspect-csv_profile'));
      await tap(find.text('确认安装此工具'));
      await tap(plugin);
      expect((await installed()).single.enabled, isFalse);
      await tap(find.text('启用此版本'));
      await tap(plugin);
      await wait(() => field('mcp-text').evaluate().isNotEmpty);
      await t.enterText(field('mcp-text'), 'code,name\n1,Orange\n2,\n');
      await tap(find.text('预览本次调用'));
      await tap(find.text('返回修改'));
      final first = (await installed()).single;
      expect(
        await t.runAsync(
          () => extensionHistory(handle: gateway.handle, pin: first.tool.pin),
        ),
        isEmpty,
      );
      await tap(find.text('预览本次调用'));
      await wait(() => field('mcp-reviewed').evaluate().isNotEmpty);
      final payload = t.widget<SelectableText>(field('mcp-reviewed')).data!;
      expect(payload, isNot(contains('private editor draft')));
      expect(payload, contains('Orange'));
      await tap(find.text('仅批准本次调用'));
      // The native event history completes after the answer becomes visible.
      await wait(
        () =>
            field('mcp-answer').evaluate().isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty,
      );
      final sent = await t.runAsync(
        () => extensionHistory(handle: gateway.handle, pin: first.tool.pin),
      );
      expect(sent!.single.state, 'completed');
      expect(
        t.widget<SelectableText>(field('mcp-answer')).data,
        allOf(contains('"rows":2'), contains('共 2 行数据，2 列。第 2 列缺 1 项。')),
      );
      if (preview != null) {
        t.view.physicalSize = const Size(765, 1450);
        await t.pumpAndSettle();
        final surface =
            shot.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        await t.runAsync(() async {
          final image = await surface.toImage(pixelRatio: 1);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File(paired ? '$preview/paired.png' : '$preview/extensions.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
        t.view.physicalSize = const Size(510, 670);
        await t.pumpAndSettle();
      }

      await tap(find.text('选择本机纯文本模板'));
      await wait(() => find.byType(LinearProgressIndicator).evaluate().isEmpty);
      if (find.text('在本机启用此模板').evaluate().isNotEmpty) {
        await tap(find.text('在本机启用此模板'));
      }
      await tap(find.text('用本机模型处理结果'));
      await wait(() => field('mcp-summary').evaluate().isNotEmpty);
      expect(t.widget<SelectableText>(field('mcp-summary')).data, isNotEmpty);
      if (paired) {
        expect(field('compute-task'), findsNothing);
        await tap(field('mcp-project-source'));
        await wait(() => field('source-pick-0').evaluate().isNotEmpty);
        expect(
          t.widget<CheckboxListTile>(field('source-pick-0')).value,
          isTrue,
        );
        await t.enterText(
          field('sources-question'),
          'How many rows were checked? Use one number.',
        );
        await tap(field('sources-ask'));
        await wait(() => find.textContaining('根据所选资料生成').evaluate().isNotEmpty);
        // The original editor remains mounted behind the two dialogs.
        final draft = find.textContaining('private editor draft');
        expect(draft, findsOneWidget);
        expect(
          find.descendant(of: field('studio-input'), matching: draft),
          findsOneWidget,
        );
        expect(
          find.descendant(of: find.byType(AlertDialog), matching: draft),
          findsNothing,
        );
        expect(
          find.descendant(of: find.byType(ExtensionsPanel), matching: draft),
          findsNothing,
        );
        await tap(
          find.descendant(
            of: find.byType(AlertDialog),
            matching: find.text('关闭'),
          ),
        );
        await t.pumpAndSettle();
        final sessions = (await t.runAsync(
          () => studioSessions(
            handle: gateway.handle,
            projectId: projectId!,
            query: '',
            archived: false,
          ),
        ))!;
        final session = (await t.runAsync(
          () =>
              openStudioSession(handle: gateway.handle, id: sessions.single.id),
        ))!;
        expect(session.turns, isEmpty);
        expect(session.draft, 'private editor draft');
        final history = (await t.runAsync(
          () => extensionHistory(handle: gateway.handle, pin: first.tool.pin),
        ))!;
        expect(history, hasLength(1));
        debugPrint(
          'STUDIO_MCP project=true privateDraft=true calls=1 localSummary=true persistentTurns=0',
        );
      }
      await tap(find.text('停用并撤销批准'));
      await tap(plugin);
      await tap(find.text('卸载工具'));
      await tap(find.text('确认卸载并清除本机记录'));
      await wait(() => find.text('已安装 · 0/32').evaluate().isNotEmpty);
      expect(await installed(), isEmpty);
      if (paired) {
        await tap(field('paired-end'));
        await wait(() => find.textContaining('服务确认撤销').evaluate().isNotEmpty);
        expect(field('paired-status'), findsNothing);
        expect(
          t.widget<TextField>(field('mcp-pair-code')).controller!.text,
          isEmpty,
        );
        debugPrint(
          'MCP_PAIRED_UI csvRows=2 approved=true skill=true revoked=true',
        );
      }
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'MCP_UI installOff=true abandonedCalls=0 csvRows=2 summary=true removed=true',
      );
    },
  );
}
