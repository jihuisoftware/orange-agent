import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:orange_desktop/owned_node_panel.dart';
import 'package:orange_desktop/src/rust/api/host.dart';
import 'package:orange_desktop/src/rust/api/owned_node.dart';
import 'package:orange_desktop/src/rust/frb_generated.dart';

// Transport fixture. The paired file rehearsal separately uses the real bridge.
class _Identity implements RustLibApi {
  String state = 'ready';
  String? error;
  final checks = <String>[];
  final unexpected = <Symbol>[];
  Completer<void>? gate;
  bool mismatch = false;
  OwnedDevice device(String id) => OwnedDevice(
    modelSha256:
        '74a4da8c9fdbcd15bd1f6d01d621410d31c6fc00986f5eb687824e7b93d7a9db',
    peer: id,
    device: id * 64,
    backend: 'cpu-llama.cpp',
    endpoint: 'https://127.0.0.1:${id == "a" ? 41001 : 41002}',
    state: id == 'a' ? state : 'ready',
  );
  @override
  Future<List<OwnedDevice>> crateApiOwnedNodeListOwnedDevices({
    required String handle,
  }) async => [if (state != 'revoked') device('a'), device('b')];
  @override
  Future<List<OwnedTask>> crateApiOwnedNodeListOwnedTasks({
    required String handle,
    required String peer,
  }) async => [];
  @override
  Future<OwnedDevice> crateApiOwnedNodeInspectOwnedDevice({
    required String handle,
    required String peer,
  }) async {
    checks.add(peer);
    await gate?.future;
    if (error == 'OWNED_DENIED') state = 'revoked';
    if (error != null) {
      throw BridgeError(code: error!, correlationId: 'secret-diagnostic');
    }
    if (state == 'revoking') state = 'revoke_required';
    return device(mismatch ? 'b' : peer);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    unexpected.add(invocation.memberName);
    throw StateError('Unexpected effect');
  }
}

void main() {
  final report = find.byKey(const ValueKey('owned-identity-report'));
  Future<void> tap(WidgetTester t, String text) async {
    final control = find.text(text);
    await t.ensureVisible(control);
    await t.pumpAndSettle();
    await t.tap(control);
    await t.pump();
  }

  Future<_Identity> boot(WidgetTester t, {String state = 'ready'}) async {
    final api = _Identity()..state = state;
    RustLib.initMock(api: api);
    addTearDown(RustLib.dispose);
    addTearDown(() => expect(api.unexpected, isEmpty));
    t.view.physicalSize = const Size(1050, 1560);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: OwnedNodePanel(handle: 'fixture')),
        ),
      ),
    );
    await tap(t, '自有设备推理');
    await tap(t, api.device('a').endpoint);
    await t.pumpAndSettle();
    expect(api.checks, isEmpty);
    return api;
  }

  testWidgets('explicit check targets one peer, expires and clears on switch', (
    t,
  ) async {
    final api = await boot(t);
    await tap(t, '联网核对设备');
    await t.pumpAndSettle();
    expect(api.checks, ['a']);
    expect(find.textContaining('已核对设备身份'), findsOneWidget);
    expect(find.textContaining('核对耗时'), findsOneWidget);
    await t.pump(const Duration(minutes: 1));
    expect(report, findsNothing);
    await tap(t, '联网核对设备');
    await t.pumpAndSettle();
    await tap(t, api.device('b').endpoint);
    await t.pumpAndSettle();
    expect(report, findsNothing);
    expect(api.checks, ['a', 'a']);
  });
  testWidgets('incompatible response cannot display verified', (t) async {
    final api = await boot(t);
    api.mismatch = true;
    await tap(t, '联网核对设备');
    await t.pumpAndSettle();
    expect(find.textContaining('已核对设备身份'), findsNothing);
    expect(find.textContaining('设备信息已变化'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('pending revocation allows only another explicit revoke', (
    t,
  ) async {
    final api = await boot(t, state: 'revoking');
    expect(find.text('撤销配对'), findsNothing);
    await tap(t, '联网核对设备');
    await t.pumpAndSettle();
    expect(find.textContaining('仍保留配对'), findsOneWidget);
    expect(find.text('撤销配对'), findsOneWidget);
    expect(find.text('预览发送内容'), findsNothing);
    expect(api.state, 'revoke_required');
    await t.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('backgrounded app drops late identity result', (t) async {
    final api = await boot(t);
    api.gate = Completer();
    await tap(t, '联网核对设备');
    expect(report, findsOneWidget);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await t.pump();
    api.gate!.complete();
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(report, findsNothing);
    expect(api.checks, ['a']);
  });
  for (final entry in const {
    'OWNED_CHECK_TIMEOUT': '核对超时',
    'OWNED_CHECK_CONNECT': '可信连接',
    'OWNED_CHECK_PROTOCOL': '接口或响应格式',
    'OWNED_CHECK_MODEL': '模型、推理后端',
    'OWNED_CHECK_IDENTITY': '身份与原配对不符',
    'OWNED_CHECK_BUSY': '暂时无法响应',
    'OWNED_CHECK_INTERRUPTED': '连接中断',
    'OWNED_CHECK_SERVICE': '未正常响应',
    'OWNED_DENIED': '本机配对已失效',
  }.entries) {
    testWidgets('diagnose ${entry.key} with no replay or credential leak', (
      t,
    ) async {
      final api = await boot(t);
      api.error = entry.key;
      await t.enterText(
        find.byType(TextField).last,
        'draft retained only on same device',
      );
      await tap(t, '联网核对设备');
      await t.pumpAndSettle();
      expect(find.textContaining(entry.value), findsOneWidget);
      expect(find.textContaining('secret-diagnostic'), findsNothing);
      expect(find.textContaining('已核对设备身份'), findsNothing);
      if (entry.key == 'OWNED_DENIED') {
        expect(find.text(api.device('a').endpoint), findsNothing);
        await tap(t, api.device('b').endpoint);
        await t.pumpAndSettle();
        expect(find.textContaining('draft retained'), findsNothing);
      }
      expect(api.checks, ['a']);
      await t.pumpWidget(const SizedBox.shrink());
    });
  }
}
