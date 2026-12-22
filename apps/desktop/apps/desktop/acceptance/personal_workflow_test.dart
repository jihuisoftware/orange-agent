import 'dart:io';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:orange_desktop/personal_media_panel.dart' show LocalMediaPanel;

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/src/rust/api/host.dart' as host;
import 'package:orange_desktop/src/rust/frb_generated.dart';
import 'package:orange_desktop/workflow_panel.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory base, workspace;
  late host.HostView session;
  late host.WorkspaceView grant;
  setUpAll(() async {
    base = await Directory.systemTemp.createTemp('oa-workflow-');
    workspace = await Directory('${base.path}/selected').create();
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_WORKFLOW_LIB']!,
      ),
    );
    session = await host.initializeHost(
      applicationDataDirectory: '${base.path}/profile',
    );
    grant = await host.authorizeWorkspace(
      handle: session.handle,
      requestId: 'personal-workflow',
      selectedDirectory: workspace.path,
    );
  });
  tearDownAll(() async {
    await host.closeHost(handle: session.handle);
    RustLib.dispose();
    await base.delete(recursive: true);
  });
  testWidgets(
    'verified workflow state, rejected writes, changes and fresh approvals',
    (t) async {
      t.view.physicalSize = const Size(1200, 1600);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.resetDevicePixelRatio);
      addTearDown(t.view.resetPhysicalSize);
      final src = File('${workspace.path}/example.rs');
      final doc = File('${workspace.path}/notes.md');
      src.writeAsStringSync('fn main() {\n // TODO shorten\n dbg!(2);\n}');
      doc.writeAsStringSync('# Example\n- [ ] Check this');
      Future<void> wait(bool Function() predicate) async {
        final time = Stopwatch()..start();
        while (!predicate()) {
          if (time.elapsed > const Duration(seconds: 8)) {
            fail('workflow assertion deadline');
          }
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump(const Duration(milliseconds: 30));
        }
      }

      Future<void> click(String text) async {
        final f = find.text(text);
        await wait(() => f.evaluate().isNotEmpty);
        await t.ensureVisible(f);
        await t.pumpAndSettle();
        await t.tap(f);
        await t.pump();
        await wait(
          () => find.byType(LinearProgressIndicator).evaluate().isEmpty,
        );
        await t.pumpAndSettle();
      }

      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: WorkflowPanel(
                handle: session.handle,
                workspace: host.HostWorkspaceRef(
                  workspaceId: grant.workspaceId,
                  permissionVersion: grant.permissionVersion,
                  sessionToken: grant.sessionToken!,
                ),
                modelId: null,
              ),
            ),
          ),
        ),
      );
      await click('本机工作自动化');
      await t.enterText(find.byType(TextField), 'example.rs');
      await click('只读核对文件版本');
      await click('放弃本次确认');
      expect(find.textContaining('规则报告 ·'), findsNothing);
      await click('只读核对文件版本');
      await t.enterText(find.byType(TextField), '60');
      await click('运行本机规则');
      await wait(
        () => find.textContaining('人工记录 60.00 秒').evaluate().isNotEmpty,
      );
      expect(find.textContaining('第 2 行 · 待办标记'), findsOneWidget);
      await click('重新核对同一批文件');
      src.writeAsStringSync('changed');
      await click('运行本机规则');
      expect(find.textContaining('规则报告 ·'), findsNothing);
      await click('文档整理');
      await t.enterText(find.byType(TextField), 'notes.md');
      await click('只读核对文件版本');
      await click('运行本机规则');
      await wait(() => find.textContaining('第 2 行 · 待办').evaluate().isNotEmpty);
      expect(find.textContaining('人工记录 60.00 秒'), findsNothing);
      doc.deleteSync();
      await t.pump(const Duration(seconds: 5));
      await wait(() => find.textContaining('规则报告 ·').evaluate().isEmpty);
      expect(find.textContaining('Check this'), findsNothing);
      expect(src.readAsStringSync(), 'changed');
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'WORKFLOW_UI rules=true rejection=true replacement=true deletion=true baseline=fixture',
      );
    },
  );

  testWidgets(
    'separate local media action has no account route or transfer approval',
    (t) async {
      const channel = MethodChannel('orange_agent/platform');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final calls = <String>[];
      final audio = base64Decode(
        'UklGRsQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YaAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
      );
      final image = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAIAAAB7QOjdAAAAD0lEQVR4nGMQVDJ2CU0DAAO/AWZ9jOJjAAAAAElFTkSuQmCC',
      );
      final data = [
        ('wav', audio),
        ('png', image),
        ('txt', Uint8List.fromList(utf8.encode('Orange 私有'))),
        ('png', audio),
      ];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        expect(call.method, 'selectLocalMedia');
        final pair = data.removeAt(0);
        return {'extension': pair.$1, 'content': pair.$2};
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await t.pumpWidget(
        const MaterialApp(home: Scaffold(body: LocalMediaPanel())),
      );
      Future<void> select() async {
        await t.tap(find.text('本机检查 PNG、WAV 或 TXT'));
        await t.pump();
        for (
          var i = 0;
          i < 150 && find.byType(LinearProgressIndicator).evaluate().isNotEmpty;
          i++
        ) {
          await t.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await t.pump(const Duration(milliseconds: 35));
        }
        expect(find.byType(LinearProgressIndicator), findsNothing);
      }

      await select();
      expect(find.text('所有采样均为静音。'), findsOneWidget);
      await select();
      expect(find.text('2 × 1 像素'), findsOneWidget);
      await select();
      expect(find.text('Orange 私有'), findsOneWidget);
      await t.pump(const Duration(minutes: 2, seconds: 1));
      expect(find.text('Orange 私有'), findsNothing);
      await select();
      expect(find.textContaining('无法检查该文件'), findsOneWidget);
      expect(calls, List.filled(4, 'selectLocalMedia'));
      expect(find.textContaining('上传附件'), findsNothing);
      await t.pumpWidget(const SizedBox());
      debugPrint(
        'LOCAL_MEDIA valid=3 mismatchRefused=true expiry=true picker=fixture',
      );
    },
  );
}
