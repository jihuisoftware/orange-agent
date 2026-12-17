import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final root = Platform.environment['OA_CHECK_ROOT']!;
  final stage = Platform.environment['OA_CHECK_PHASE']!;
  final endpoint = Platform.environment['OA_CHECK_ENDPOINT']!;
  late HostView host;
  setUpAll(() async {
    expect(root, matches(RegExp(r'^/private/tmp/oa-ident-[a-z0-9_]+$')));
    expect(Uri.parse(endpoint).host, '127.0.0.1');
    await RustLib.init(
      externalLibrary: ExternalLibrary.open(
        Platform.environment['OA_CHECK_BRIDGE']!,
      ),
    );
    host = await initializeHost(applicationDataDirectory: '$root/client');
  });
  tearDownAll(() async {
    await closeHost(handle: host.handle);
    RustLib.dispose();
  });
  testWidgets('explicit device check and revocation recovery: $stage', (
    t,
  ) async {
    t.view.physicalSize = const Size(1100, 1600);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    Future<void> settle() async {
      final deadline = DateTime.now().add(const Duration(seconds: 25));
      while (find.byType(LinearProgressIndicator).evaluate().isNotEmpty) {
        if (DateTime.now().isAfter(deadline)) {
          fail('device check did not settle');
        }
        await t.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await t.pump(const Duration(milliseconds: 30));
      }
      await t.pumpAndSettle();
    }

    Future<void> tap(String label) async {
      final control = find.text(label);
      await t.ensureVisible(control);
      await t.pumpAndSettle();
      await t.tap(control);
      await t.pump();
      await settle();
    }

    Future<List<OwnedDevice>?> devices() =>
        t.runAsync(() => listOwnedDevices(handle: host.handle));
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: OwnedNodePanel(handle: host.handle),
          ),
        ),
      ),
    );
    await tap('自有设备推理');
    if (stage == 'pair') {
      expect(await devices(), isEmpty);
      await t.enterText(
        find.byType(TextField).first,
        File('$root/node/pair.json').readAsStringSync(),
      );
      await tap('本机核对配对信息');
      expect(find.textContaining(endpoint), findsOneWidget);
      await tap('确认联网配对');
    } else {
      await tap(endpoint);
    }
    expect(find.byKey(const ValueKey('owned-identity-report')), findsNothing);
    await tap('联网核对设备');
    expect(find.byKey(const ValueKey('owned-identity-report')), findsOneWidget);
    switch (stage) {
      case 'pair':
        expect(find.textContaining('已核对设备身份'), findsOneWidget);
        expect(find.textContaining('核对耗时'), findsOneWidget);
        expect((await devices())!.single.state, 'ready');
        debugPrint('CHECK_PAIRED explicit=true credentials=true identity=true');
      case 'offline':
        expect(find.textContaining('未能建立可信连接'), findsOneWidget);
        expect((await devices())!.single.state, 'ready');
        await tap('撤销配对');
        await tap('确认');
        expect((await devices())!.single.state, 'revoking');
        expect(find.text('预览发送内容'), findsNothing);
        debugPrint(
          'CHECK_OFFLINE connectFailed=true pending=true blocked=true',
        );
      case 'return':
        expect(find.textContaining('仍保留配对'), findsOneWidget);
        expect(find.textContaining('已核对设备身份'), findsNothing);
        expect((await devices())!.single.state, 'revoke_required');
        expect(find.text('预览发送内容'), findsNothing);
        await tap('联网核对设备');
        expect((await devices())!.single.state, 'revoke_required');
        await tap('撤销配对');
        await tap('确认');
        expect(await devices(), isEmpty);
        debugPrint('CHECK_RECOVERY rechecked=2 reenabled=false revoked=true');
      case 'denied':
        expect(find.textContaining('本机配对已失效'), findsOneWidget);
        expect(find.text(endpoint), findsNothing);
        expect(find.text('预览发送内容'), findsNothing);
        expect(await devices(), isEmpty);
        debugPrint('CHECK_DENIED remoteRevocation=true hidden=true');
      default:
        fail('invalid stage');
    }
    await t.pumpWidget(const SizedBox.shrink());
  });
}
