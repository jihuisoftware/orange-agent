import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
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
