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
  final base = Platform.environment['ORANGE_CARGO_WORKSPACE']!;
  late String handle;
  late WorkspaceView w;
  late HostWorkspaceRef scope;
  setUpAll(() async {
    expect(
      base,
      matches(RegExp(r'^/private/tmp/oa-cargo-test-[a-zA-Z0-9_-]+$')),
    );
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['ORANGE_CARGO_BRIDGE']!,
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
    'verify frozen multi-package reports, reject drift and new members',
    () async {
      final r = await inspect();
      expect(r.phase, 'proposed');
      expect(r.paths, hasLength(8));
      expect(r.recheckedPassed, 4);
      expect(r.coding!.steps.last.state, 'verified');
      for (final name in [
        'Cargo.lock',
        'Cargo.toml',
        'crates/labels/Cargo.toml',
        'crates/review/tests/rules.rs',
        'crates/labels/src/lib.rs',
      ]) {
        final f = File('$base/sheet/$name');
        final original = f.readAsBytesSync();
        try {
          f.writeAsBytesSync([...original, 10]);
          await expectLater(inspect(), throwsA(isA<BridgeError>()));
        } finally {
          f.writeAsBytesSync(original);
        }
      }
      final extra = Directory('$base/sheet/crates/new_member')..createSync();
      try {
        await expectLater(inspect(), throwsA(isA<BridgeError>()));
      } finally {
        extra.deleteSync();
      }
      expect((await inspect()).fingerprint, r.fingerprint);
    },
  );
  testWidgets('multi-package inventory and report withdrawn on revocation', (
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

    await wait(find.text('已核对 Cargo.lock 和成员清单'));
    expect(find.text('crates/labels'), findsOneWidget);
    expect(find.text('crates/review'), findsOneWidget);
    expect(find.textContaining('复测通过 4'), findsOneWidget);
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
    expect(find.text('crates/labels'), findsNothing);
    await t.pumpWidget(const SizedBox());
    debugPrint(
      'CARGO_UI members=2 lockVerified=true driftDenied=true revoked=true',
    );
  });
}
