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
  final base = Platform.environment['ORANGE_DART_REPAIR_ROOT']!;
  late String handle;
  late WorkspaceView w;
  late HostWorkspaceRef scope;
  setUpAll(() async {
    expect(
      base,
      matches(RegExp(r'^/private/tmp/oa-dart-case-[a-zA-Z0-9_-]+$')),
    );
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_DART_REPAIR_BRIDGE']!,
      ),
    );
    handle = (await initializeHost(applicationDataDirectory: '$base/client'))
        .handle;
    w = await authorizeWorkspace(
      handle: handle,
      requestId: 'compiler-approval',
      selectedDirectory: '$base/sample',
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
      inspectProjectReportV4(handle: handle, scope: scope);
  test(
    'real v5 Dart report rejects invented test counts and modified files',
    () async {
      final r = await inspect();
      expect(r.phase, 'proposed');
      expect(r.diagnostics, contains('undefined_method'));
      expect(r.passed, 0);
      expect(r.failed, 0);
      expect(r.recheckedPassed, 3);
      expect(r.coding!.steps.last.state, 'verified');
      final f = File('$base/sample/orange-project.json');
      final raw = f.readAsStringSync();
      for (final key in ['baseline', 'verified']) {
        final edited = jsonDecode(raw);
        edited[key]['passed'] = 7;
        f.writeAsStringSync(jsonEncode(edited));
        await expectLater(inspect(), throwsA(isA<BridgeError>()));
      }
      f.writeAsStringSync(raw);
      for (final fault in [
        'file',
        'line',
        'suite',
        'compiler',
        'invented',
        'rustc',
        'trace',
      ]) {
        final bad = jsonDecode(raw);
        final c = bad['coding'];
        switch (fault) {
          case 'file':
            bad['baseline']['diagnostics'] = r.diagnostics.replaceFirst(
              'lib/label.dart',
              'lib/other.dart',
            );
          case 'line':
            bad['baseline']['diagnostics'] = r.diagnostics.replaceFirst(
              ':3:16',
              ':0:16',
            );
          case 'suite':
            c['suite_sha256'] = 'fe' * 32;
          case 'compiler':
            c['steps'][0]['passed'] = 2;
          case 'invented':
            bad['verified']['passed'] = 77;
            c['steps'].last['passed'] = 77;
          case 'rustc':
            c['steps'][0]['method'] = 'rustc';
          case 'trace':
            c['steps'][0]['state'] = 'improved';
        }
        f.writeAsStringSync(jsonEncode(bad));
        await expectLater(inspect(), throwsA(isA<BridgeError>()));
      }
      f.writeAsStringSync(raw);
      final src = File('$base/sample/lib/label.dart');
      final text = src.readAsStringSync();
      src.writeAsStringSync('$text\n');
      await expectLater(inspect(), throwsA(isA<BridgeError>()));
      src.writeAsStringSync(text);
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

    await wait(find.byKey(const ValueKey('dart-preflight')));
    expect(
      find.textContaining('lib/label.dart · 第 3 行，第 16 列'),
      findsOneWidget,
    );
    expect(find.textContaining('lib/size.dart · 第 2 行，第 5 列'), findsOneWidget);
    expect(find.textContaining('2 个入口通过，1 个失败'), findsOneWidget);
    expect(find.textContaining('复测通过 3'), findsOneWidget);
    expect(find.textContaining('已恢复编译'), findsOneWidget);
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
    expect(find.byKey(const ValueKey('dart-preflight')), findsNothing);
    debugPrint(
      'DART_UI positions=2 traceChecked=true forgedDenied=true staleHidden=true revoked=true',
    );
  });
}
