import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/chat_gateway.dart';
import 'package:orange_desktop/project_report_panel.dart';
import 'package:orange_desktop/src/rust/api/checks.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final base = Platform.environment['ORANGE_CREATE_ROOT']!;
  late String handle;
  late WorkspaceView w;
  late HostWorkspaceRef scope;
  setUpAll(() async {
    expect(base, matches(RegExp(r'^/private/tmp/oa-proj-[a-zA-Z0-9_-]+$')));
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_CREATE_BRIDGE']!,
      ),
    );
    handle = (await initializeHost(applicationDataDirectory: '$base/client'))
        .handle;
    w = await authorizeWorkspace(
      handle: handle,
      requestId: 'compiler-approval',
      selectedDirectory: '$base/sheet',
    );
    scope = HostWorkspaceRef(
      workspaceId: w.workspaceId,
      permissionVersion: w.permissionVersion,
      sessionToken: w.sessionToken!,
    );
  });
  tearDownAll(() async {
    await closeHost(handle: handle);
    RustLib.dispose();
  });
  Future<ProjectReportView> inspect() =>
      inspectProjectReportV2(handle: handle, scope: scope);
  test(
    'v4 creation report checks the body, digest, inventory and destination',
    () async {
      final r = await inspect();
      expect(r.phase, 'proposed');
      expect(r.coding!.created.single.path, 'src/labels.rs');
      expect(r.paths, isNot(contains('src/labels.rs')));
      expect(r.passed, 0);
      expect(r.failed, 0);
      expect(r.recheckedPassed, 3);
      expect(r.coding!.steps.last.state, 'verified');
      final f = File('$base/sheet/orange-project.json');
      final raw = f.readAsStringSync();
      for (final key in ['baseline', 'verified']) {
        final edited = jsonDecode(raw);
        edited[key]['passed'] = 7;
        f.writeAsStringSync(jsonEncode(edited));
        await expectLater(inspect(), throwsA(isA<BridgeError>()));
      }
      f.writeAsStringSync(raw);
      final dest = File('$base/sheet/src/labels.rs');
      dest.writeAsStringSync('external file');
      await expectLater(inspect(), throwsA(isA<BridgeError>()));
      dest.deleteSync();
      Directory(dest.path).createSync();
      await expectLater(inspect(), throwsA(isA<BridgeError>()));
      Directory(dest.path).deleteSync();
      for (final kind in ['contents', 'hash', 'manifest', 'method']) {
        final forged = jsonDecode(raw);
        final c = forged['coding'];
        switch (kind) {
          case 'contents':
            forged['diff'] = r.diff.replaceFirst(
              '+pub fn normalize',
              '+pub fn incorrect',
            );
          case 'hash':
            c['created']['src/labels.rs'] = 'ff' * 32;
          case 'manifest':
            c['created']['Cargo.toml'] = 'ff' * 32;
          case 'method':
            c['steps'][0]['method'] = 'untrusted_write';
        }
        f.writeAsStringSync(jsonEncode(forged));
        await expectLater(inspect(), throwsA(isA<BridgeError>()));
      }
      f.writeAsStringSync(raw);
      expect((await inspect()).fingerprint, r.fingerprint);
    },
  );
  testWidgets('report explains the missing baseline and hides on revocation', (
    t,
  ) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(630, 1050);
    addTearDown(t.view.resetDevicePixelRatio);
    addTearDown(t.view.resetPhysicalSize);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: ProjectReportPanel(
              gateway: ChatGateway(handle),
              workspaces: [w],
            ),
          ),
        ),
      ),
    );
    Future<void> click(Finder f) async {
      await t.ensureVisible(f);
      await t.pumpAndSettle();
      await t.tap(f);
      await t.pumpAndSettle();
    }

    await click(find.byType(DropdownButtonFormField<String>));
    await click(find.text(w.displayPath).last);
    await t.tap(find.text('读取并核对报告'));
    Future<void> wait(Finder f) async {
      final until = DateTime.now().add(const Duration(seconds: 15));
      while (f.evaluate().isEmpty) {
        if (DateTime.now().isAfter(until)) {
          fail('missing report status $f');
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await t.pump(const Duration(milliseconds: 120));
      }
    }

    await wait(find.textContaining('原始项目编译失败'));
    expect(find.textContaining('复测通过 3'), findsOneWidget);
    expect(find.textContaining('拟创建 1 个文件'), findsOneWidget);
    expect(find.text('新增文件'), findsOneWidget);
    expect(find.text('修改已有文件'), findsOneWidget);
    await click(find.byKey(const ValueKey('change-src/labels.rs')));
    final details = find.byKey(const ValueKey('diff-src/labels.rs'));
    expect(
      t.widget<SelectableText>(details).data,
      contains('+++ b/new/src/labels.rs'),
    );
    expect(
      t.widget<SelectableText>(details).data,
      contains('+pub fn normalize'),
    );
    await click(find.byKey(const ValueKey('change-src/lib.rs')));
    expect(
      t
          .widget<SelectableText>(find.byKey(const ValueKey('diff-src/lib.rs')))
          .data,
      contains('+pub mod labels;'),
    );
    expect(find.textContaining('3/0'), findsNothing);
    await t.runAsync(
      () => revokeWorkspace(
        handle: handle,
        workspaceId: w.workspaceId,
        expectedVersion: w.permissionVersion,
      ),
    );
    await t.pump(const Duration(seconds: 6));
    await wait(find.textContaining('报告或权限已变化'));
    expect(find.byKey(const ValueKey('coding-goal')), findsNothing);
    await t.pumpWidget(const SizedBox());
    expect(find.byKey(const ValueKey('creation-summary')), findsNothing);
    expect(details, findsNothing);
    debugPrint(
      'CREATE_UI verified=3 paths=2 forgedDenied=true collisionDenied=true revoked=true',
    );
  });
}
