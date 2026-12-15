import 'dart:io';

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
}
